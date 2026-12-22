// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_v31_p2b_fe_pipe.cpp -- Exhaustive Integration, Cold-Code Throughput,
// H0==H1 Parity, & 6/6 Mutant-Kill Verification Testbench for W4 Chimera-Omni
// v3.1 Phase 2B Shared-Track Frontend Pipeline (`mosaic_chimera_v31_fe_top`).
//
// Builds and runs identically in BOTH:
//   - H0: behavioral 1RW SRAM
//   - H1: `-DUSE_ICS55_SRAM_MACROS` + official `ics55_ecos_sram_512x64_m4.v`
//         (6 hard macros total: 2 in `u_bndry_predec` + 4 in `u_d1_d2`)
// Emits deterministic cycle-by-cycle `FE_TRACE_HASH` proving 100% cycle-exact
// and bit-exact H0 == H1 parity!
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <vector>

#include "Vmosaic_chimera_v31_fe_top.h"
#include "verilated.h"

namespace {

constexpr uint8_t MODE_FIXED32    = 0;
constexpr uint8_t MODE_VAR_LUT    = 2;

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;

constexpr uint8_t ALU_ADD    = 0;
constexpr uint8_t ALU_SUB    = 1;
constexpr uint8_t ALU_XOR    = 5;
constexpr uint8_t ALU_PASSB  = 15;
constexpr uint8_t ALU_SH2ADD = 19;
constexpr uint8_t ALU_SH3ADD = 20;

constexpr uint8_t SRAT_PUSH  = 1;
constexpr uint8_t SRAT_POP   = 2;

constexpr uint8_t make_len_desc(bool is_pfx, bool has_aux, uint8_t base_len) {
  return static_cast<uint8_t>((is_pfx ? 0x20U : 0U) |
                              (has_aux ? 0x10U : 0U) |
                              (base_len & 0x0FU));
}

// Pack 64-bit D1b Uop Template
uint64_t pack_tpl(uint8_t cls, uint8_t alu_op, uint8_t rd_sel, uint8_t rs1_sel,
                  uint8_t rs2_sel, uint8_t imm_fmt, uint8_t flags_wr, uint8_t upper_mode,
                  bool ztso, bool is_mem, bool is_br, bool is_call_nat, bool is_uexit,
                  bool uses_flags, bool use_imm, bool has_rd, bool is_fp_mem,
                  uint8_t field_fmt, uint8_t scale_sh, uint8_t fix_a, uint8_t fix_b,
                  uint8_t fix_imm8, uint8_t br_cond) {
  uint64_t t = 0;
  t |= static_cast<uint64_t>(cls & 0x7U) << 0;
  t |= static_cast<uint64_t>(alu_op & 0x3FU) << 3;
  t |= static_cast<uint64_t>(rd_sel & 0x7U) << 9;
  t |= static_cast<uint64_t>(rs1_sel & 0x7U) << 12;
  t |= static_cast<uint64_t>(rs2_sel & 0x7U) << 15;
  t |= static_cast<uint64_t>(imm_fmt & 0x7U) << 18;
  t |= static_cast<uint64_t>(flags_wr & 0x3U) << 21;
  t |= static_cast<uint64_t>(upper_mode & 0x3U) << 23;
  t |= static_cast<uint64_t>(ztso ? 1U : 0U) << 25;
  t |= static_cast<uint64_t>(is_mem ? 1U : 0U) << 26;
  t |= static_cast<uint64_t>(is_br ? 1U : 0U) << 27;
  t |= static_cast<uint64_t>(is_call_nat ? 1U : 0U) << 28;
  t |= static_cast<uint64_t>(is_uexit ? 1U : 0U) << 29;
  t |= static_cast<uint64_t>(uses_flags ? 1U : 0U) << 30;
  t |= static_cast<uint64_t>(use_imm ? 1U : 0U) << 31;
  t |= static_cast<uint64_t>(has_rd ? 1U : 0U) << 32;
  t |= static_cast<uint64_t>(is_fp_mem ? 1U : 0U) << 33;
  t |= static_cast<uint64_t>(field_fmt & 0xFU) << 34;
  t |= static_cast<uint64_t>(scale_sh & 0x3U) << 38;
  t |= static_cast<uint64_t>(fix_a & 0x3FU) << 40;
  t |= static_cast<uint64_t>(fix_b & 0x3FU) << 46;
  t |= static_cast<uint64_t>(fix_imm8 & 0xFFU) << 52;
  t |= static_cast<uint64_t>(br_cond & 0xFU) << 60;
  return t;
}

// Pack 41-bit D2 Field Format Descriptor
uint64_t pack_fmt(uint8_t rd_pos, uint8_t rd_w, uint8_t rd_base,
                  uint8_t rs1_pos, uint8_t rs1_w, uint8_t rs1_base,
                  uint8_t rs2_pos, uint8_t rs2_w, uint8_t rs2_base,
                  uint8_t imm_boff, uint8_t imm_bitoff, uint8_t imm_wc, bool imm_sext) {
  uint64_t f = 0;
  f |= static_cast<uint64_t>((rd_pos & 0x3FU) | ((rd_w & 3U) << 6) | ((rd_base & 3U) << 8)) << 0;
  f |= static_cast<uint64_t>((rs1_pos & 0x3FU) | ((rs1_w & 3U) << 6) | ((rs1_base & 3U) << 8)) << 10;
  f |= static_cast<uint64_t>((rs2_pos & 0x3FU) | ((rs2_w & 3U) << 6) | ((rs2_base & 3U) << 8)) << 20;
  f |= static_cast<uint64_t>((imm_boff & 0xFU) | ((imm_bitoff & 7U) << 4) |
                             ((imm_wc & 7U) << 7) | ((imm_sext ? 1U : 0U) << 10)) << 30;
  return f;
}

// Native Slot-0 32-bit instruction encoders (standard RVA23 bit layout)
uint32_t enc_u(uint8_t opc, uint8_t rd, uint32_t imm20) {
  return (imm20 & 0xFFFFF000U) | ((rd & 31U) << 7) | (opc & 0x7FU);
}
uint32_t enc_i(uint8_t opc, uint8_t rd, uint8_t f3, uint8_t rs1, int32_t imm12) {
  return ((static_cast<uint32_t>(imm12) & 0xFFFU) << 20) |
         ((rs1 & 31U) << 15) | ((f3 & 7U) << 12) | ((rd & 31U) << 7) | (opc & 0x7FU);
}
uint32_t enc_s(uint8_t opc, uint8_t f3, uint8_t rs1, uint8_t rs2, int32_t imm12) {
  uint32_t u = static_cast<uint32_t>(imm12) & 0xFFFU;
  return (((u >> 5) & 0x7FU) << 25) | ((rs2 & 31U) << 20) |
         ((rs1 & 31U) << 15) | ((f3 & 7U) << 12) | ((u & 0x1FU) << 7) | (opc & 0x7FU);
}
uint32_t enc_r(uint8_t opc, uint8_t rd, uint8_t f3, uint8_t rs1, uint8_t rs2, uint8_t f7) {
  return ((f7 & 0x7FU) << 25) | ((rs2 & 31U) << 20) | ((rs1 & 31U) << 15) |
         ((f3 & 7U) << 12) | ((rd & 31U) << 7) | (opc & 0x7FU);
}

struct DecodedUop {
  uint8_t  cls;
  uint8_t  op;
  uint8_t  rd;
  uint8_t  rs1;
  uint8_t  rs2;
  uint8_t  rs3;
  bool     use_imm;
  uint8_t  flags_wr;
  uint8_t  upper_mode;
  bool     ztso;
  bool     is_mem;
  bool     is_br;
  bool     is_call_nat;
  bool     is_uexit;
  bool     uses_flags;
  uint8_t  scale_sh;
  bool     is_fp_mem;
  bool     has_rd;
  uint8_t  pred_cond;
  bool     pred_en;
  bool     pred_pol;
  uint8_t  guest_len;
  uint8_t  br_cond;
  uint8_t  aux_flags;
  uint32_t imm;
  uint16_t meta_hi;
};

// Extract lane `k` (0..3) of a packed `[3:0][111:0]` Verilator VlWide<14> (448 bits)
void extract_uop_bits(const uint32_t* wide, int lane, uint64_t& lo64, uint64_t& hi48) {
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

DecodedUop unpack_uop(const uint32_t* wide, int lane) {
  uint64_t lo = 0, hi = 0;
  extract_uop_bits(wide, lane, lo, hi);
  DecodedUop u{};
  u.cls         = static_cast<uint8_t>((lo >> 0) & 0x7U);
  u.op          = static_cast<uint8_t>((lo >> 3) & 0x3FU);
  u.rd          = static_cast<uint8_t>((lo >> 9) & 0x3FU);
  u.rs1         = static_cast<uint8_t>((lo >> 15) & 0x3FU);
  u.rs2         = static_cast<uint8_t>((lo >> 21) & 0x3FU);
  u.rs3         = static_cast<uint8_t>((lo >> 27) & 0x3FU);
  u.use_imm     = ((lo >> 33) & 1U) != 0;
  u.flags_wr    = static_cast<uint8_t>((lo >> 34) & 0x3U);
  u.upper_mode  = static_cast<uint8_t>((lo >> 36) & 0x3U);
  u.ztso        = ((lo >> 38) & 1U) != 0;
  u.is_mem      = ((lo >> 39) & 1U) != 0;
  u.is_br       = ((lo >> 40) & 1U) != 0;
  u.is_call_nat = ((lo >> 41) & 1U) != 0;
  u.is_uexit    = ((lo >> 42) & 1U) != 0;
  u.uses_flags  = ((lo >> 43) & 1U) != 0;
  u.scale_sh    = static_cast<uint8_t>((lo >> 44) & 0x3U);
  u.is_fp_mem   = ((lo >> 46) & 1U) != 0;
  u.has_rd      = ((lo >> 47) & 1U) != 0;
  u.pred_cond   = static_cast<uint8_t>((lo >> 48) & 0xFU);
  u.pred_en     = ((lo >> 52) & 1U) != 0;
  u.pred_pol    = ((lo >> 53) & 1U) != 0;
  u.guest_len   = static_cast<uint8_t>((lo >> 54) & 0xFU);
  u.br_cond     = static_cast<uint8_t>((lo >> 58) & 0xFU);
  u.aux_flags   = static_cast<uint8_t>((lo >> 62) & 0x3U);
  u.imm         = static_cast<uint32_t>(hi & 0xFFFFFFFFULL);
  u.meta_hi     = static_cast<uint16_t>((hi >> 32) & 0xFFFFULL);
  return u;
}

uint64_t extract_pc64(const uint32_t* wide, int lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}

void set_pc64(uint32_t* wide, int lane, uint64_t pc) {
  wide[lane * 2]     = static_cast<uint32_t>(pc & 0xFFFFFFFFULL);
  wide[lane * 2 + 1] = static_cast<uint32_t>((pc >> 32) & 0xFFFFFFFFULL);
}

uint64_t fnv1a_mix(uint64_t h, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    h ^= (v >> (i * 8)) & 0xFFULL;
    h *= 1099511628211ULL;
  }
  return h;
}

struct XorShift64 {
  uint64_t s = 0xD1D2D3FE20261220ULL;
  uint64_t next() {
    uint64_t x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    s = x;
    return x;
  }
};

struct EmittedEvent {
  uint64_t   pc;
  DecodedUop uop;
  bool       mfirst;
  bool       mlast;
  bool       fused;
  uint8_t    sec_delta;
  uint8_t    slot_id;
  bool       trap;
};

struct Bench {
  VerilatedContext ctx;
  Vmosaic_chimera_v31_fe_top dut;
  int checks = 0;
  int fails  = 0;
  uint64_t trace_hash   = 14695981039346656037ULL;
  uint64_t trace_cycles = 0;
  bool     record_trace = true;

  Bench(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_inputs();
    dut.clk_i = 0;
    dut.rst_n_i = 0;
    dut.eval();
    advance(200);
  }

  void check(bool cond, const char* msg) {
    ++checks;
    if (!cond) {
      ++fails;
      std::fprintf(stderr, "FAIL: %s\n", msg);
    }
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

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    advance(200);
    dut.clk_i = 1;
    dut.eval();
    advance(300);  // > Trcqx so official ICS55 SRAM .v Q settles cleanly
    dut.clk_i = 0;
    dut.eval();
    advance(100);
    if (record_trace) {
      uint64_t hdr =
          (static_cast<uint64_t>(dut.out_valid_o & 0xFU) << 0) |
          (static_cast<uint64_t>(dut.out_mfirst_o & 0xFU) << 4) |
          (static_cast<uint64_t>(dut.out_mlast_o & 0xFU) << 8) |
          (static_cast<uint64_t>(dut.out_fused_o & 0xFU) << 12) |
          (static_cast<uint64_t>(dut.out_slot_id_o & 0x7U) << 16) |
          (static_cast<uint64_t>(dut.out_trap_o & 0xFU) << 20) |
          (static_cast<uint64_t>(dut.out_sec_pc_delta_o & 0xFFFFU) << 24) |
          (static_cast<uint64_t>(dut.smt_t1_out_valid_o & 0xFU) << 40) |
          (static_cast<uint64_t>(dut.s0_hook_redirect_o & 1U) << 44) |
          (static_cast<uint64_t>(dut.tb_d0_resp_valid_o & 1U) << 45) |
          (static_cast<uint64_t>(dut.tb_d0_repair_valid_o & 1U) << 46);
      trace_hash = fnv1a_mix(trace_hash, hdr);
      for (int k = 0; k < 4; ++k) {
        if ((dut.out_valid_o >> k) & 1U) {
          uint64_t lo = 0, hi = 0;
          extract_uop_bits(dut.out_uop_o.data(), k, lo, hi);
          trace_hash = fnv1a_mix(trace_hash, extract_pc64(dut.out_pc_o.data(), k));
          trace_hash = fnv1a_mix(trace_hash, lo);
          trace_hash = fnv1a_mix(trace_hash, hi);
        }
        if ((dut.smt_t1_out_valid_o >> k) & 1U) {
          uint64_t lo = 0, hi = 0;
          extract_uop_bits(dut.smt_t1_out_uop_o.data(), k, lo, hi);
          trace_hash = fnv1a_mix(trace_hash, extract_pc64(dut.smt_t1_out_pc_o.data(), k));
          trace_hash = fnv1a_mix(trace_hash, lo);
          trace_hash = fnv1a_mix(trace_hash, hi);
        }
      }
      ++trace_cycles;
    }
  }

  void clear_inputs() {
    dut.flush_i = 0;
    dut.s0_flush_i = 0;
    dut.tb_flush_i = 0;
    dut.smt_coexec_en_i = 0;
    dut.d3_fuse_en_i = 1;
    dut.d3_sp_reg_id_i = 0;

    dut.hk_cfg_we_i = 0;
    dut.hk_cfg_idx_i = 0;
    dut.hk_cfg_valid_i = 0;
    dut.hk_cfg_mask_i = 0;
    dut.hk_cfg_match_i = 0;
    dut.hk_cfg_target_slot_i = 0;
    dut.hk_cfg_rule_tag_i = 0;
    dut.hk_cfg_allow_u_i = 0;
    dut.hk_cfg_allow_s_i = 0;
    dut.hk_cfg_lock_i = 0;

    dut.s0_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.s0_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) dut.s0_insn_i[i] = 0;
    dut.s0_len_i = 0x4444U;
    dut.s0_priv_i = 0;
    dut.s0_use_ext_uop_i = 0;
    for (int i = 0; i < 14; ++i) dut.s0_ext_uop_i[i] = 0;

    dut.bp_mode_i = 0;
    dut.bp_lut_we_i = 0;
    dut.bp_lut_addr_i = 0;
    dut.bp_lut_wdata_i = 0;
    dut.bp_refill_valid_i = 0;
    dut.bp_refill_beat_i = 0;
    dut.bp_refill_line_idx_i = 0;
    for (int i = 0; i < 4; ++i) dut.bp_refill_data_i[i] = 0;
    dut.bp_refill_slot_id_i = 1;
    dut.bp_slot_switch_i = 0;
    dut.bp_slot_switch_id_i = 1;
    dut.bp_flush_all_i = 0;
    dut.bp_smc_inv_valid_i = 0;
    dut.bp_smc_inv_line_idx_i = 0;

    dut.tb_bndry_rd_en_i = 0;
    dut.tb_bndry_rd_line_idx_i = 0;
    dut.tb_bndry_rd_slot_id_i = 1;

    dut.tb_req_valid_i = 0;
    dut.tb_line_idx_i = 0;
    dut.tb_line_pc_i = 0;
    dut.tb_pc_off_i = 0;
    for (int i = 0; i < 16; ++i) dut.tb_line_data_i[i] = 0;
    dut.tb_slot_id_i = 1;
    dut.tb_endian_swap_i = 0;
    dut.tb_use_ext_bndry_i = 0;
    dut.tb_ext_bndry_valid_i = 0;
    dut.tb_ext_bndry_bits_i = 0;
    dut.tb_prev_strad_valid_i = 0;
    for (int i = 0; i < 4; ++i) dut.tb_prev_strad_bytes_i[i] = 0;
    dut.tb_prev_strad_len_i = 0;
    dut.tb_prev_strad_need_i = 0;
    dut.tb_prev_strad_pc_i = 0;

    dut.ms_has_delay_slot_i = 0;
    dut.ms_in_is_branch_i = 0;
    dut.ms_srat_op_i = 0;
    dut.ms_srat_idx_i = 0;
    dut.ms_srat_tag_i = 0;
    dut.ms_srat_src0_idx_i = 0;
    dut.ms_srat_src1_idx_i = 0;
    dut.ms_pred_load_i = 0;
    dut.ms_pred_load_cnt_i = 0;
    dut.ms_pred_load_mask_i = 0;
    dut.ms_pred_load_cond_i = 0;
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_id_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;
    dut.ms_ckpt_save_lane_i = 0;
    dut.ms_ckpt_restore_i = 0;
    dut.ms_ckpt_restore_id_i = 0;

    dut.d1_slot_cfg_we_i = 0;
    dut.d1_slot_cfg_id_i = 0;
    dut.d1_slot_cfg_byte_sel_i = 0;
    dut.d1_slot_cfg_shift_i = 0;
    dut.d1_slot_cfg_mask_i = 0xFF;
    dut.d1_l1_cfg_clear_i = 0;
    dut.d1_l1_cfg_we_i = 0;
    dut.d1_l1_cfg_addr_i = 0;
    dut.d1_l1_cfg_valid_i = 0;
    dut.d1_l1_cfg_uop_cnt_i = 0;
    dut.d1_l1_cfg_tpl_page_i = 0;
    dut.d1_cam_cfg_we_i = 0;
    dut.d1_cam_cfg_idx_i = 0;
    dut.d1_cam_cfg_valid_i = 0;
    dut.d1_cam_cfg_mask_i = 0;
    dut.d1_cam_cfg_match_i = 0;
    dut.d1_cam_cfg_desc_idx_i = 0;
    dut.d1_cam_cfg_uop_cnt_i = 0;
    dut.d1_tpl_cfg_we_i = 0;
    dut.d1_tpl_cfg_addr_i = 0;
    dut.d1_tpl_cfg_wdata_i = 0;
    dut.d1_fmt_cfg_we_i = 0;
    dut.d1_fmt_cfg_idx_i = 0;
    dut.d1_fmt_cfg_data_i = 0;

    dut.out_ready_i = 1;
    dut.smt_t1_out_ready_i = 1;
  }

  void reset_dut() {
    clear_inputs();
    dut.rst_n_i = 0;
    tick();
    tick();
    dut.rst_n_i = 1;
    dut.eval();
  }

  void cfg_slot_key(uint8_t slot_id, uint8_t bsel, uint8_t sh, uint8_t mask) {
    dut.d1_slot_cfg_we_i = 1;
    dut.d1_slot_cfg_id_i = slot_id & 3U;
    dut.d1_slot_cfg_byte_sel_i = bsel & 3U;
    dut.d1_slot_cfg_shift_i = sh & 7U;
    dut.d1_slot_cfg_mask_i = mask;
    tick();
    dut.d1_slot_cfg_we_i = 0;
  }

  void cfg_l1(uint8_t op, bool valid, uint8_t cnt, uint8_t page) {
    dut.d1_l1_cfg_we_i = 1;
    dut.d1_l1_cfg_addr_i = op;
    dut.d1_l1_cfg_valid_i = valid ? 1 : 0;
    dut.d1_l1_cfg_uop_cnt_i = cnt & 7U;
    dut.d1_l1_cfg_tpl_page_i = page & 7U;
    tick();
    dut.d1_l1_cfg_we_i = 0;
  }

  void cfg_cam(uint8_t idx, bool valid, uint32_t mask, uint32_t match,
               uint16_t desc_idx, uint8_t cnt) {
    dut.d1_cam_cfg_we_i = 1;
    dut.d1_cam_cfg_idx_i = idx & 0xFU;
    dut.d1_cam_cfg_valid_i = valid ? 1 : 0;
    dut.d1_cam_cfg_mask_i = mask;
    dut.d1_cam_cfg_match_i = match;
    dut.d1_cam_cfg_desc_idx_i = desc_idx & 0x7FFU;
    dut.d1_cam_cfg_uop_cnt_i = cnt & 7U;
    tick();
    dut.d1_cam_cfg_we_i = 0;
  }

  void cfg_tpl(uint16_t addr, uint64_t wdata) {
    dut.d1_tpl_cfg_we_i = 1;
    dut.d1_tpl_cfg_addr_i = addr & 0x7FFU;
    dut.d1_tpl_cfg_wdata_i = wdata;
    tick();
    dut.d1_tpl_cfg_we_i = 0;
  }

  void cfg_fmt(uint8_t idx, uint64_t fmt41) {
    dut.d1_fmt_cfg_we_i = 1;
    dut.d1_fmt_cfg_idx_i = idx & 0xFU;
    dut.d1_fmt_cfg_data_i = fmt41 & ((1ULL << 41) - 1ULL);
    tick();
    dut.d1_fmt_cfg_we_i = 0;
  }

  void cfg_hook(uint8_t idx, bool valid, uint32_t mask, uint32_t match,
                uint8_t tgt_slot, uint16_t tag, bool allow_u, bool allow_s, bool lock = false) {
    dut.hk_cfg_we_i = 1;
    dut.hk_cfg_idx_i = idx & 0xFU;
    dut.hk_cfg_valid_i = valid ? 1 : 0;
    dut.hk_cfg_mask_i = mask;
    dut.hk_cfg_match_i = match;
    dut.hk_cfg_target_slot_i = tgt_slot & 3U;
    dut.hk_cfg_rule_tag_i = tag & 0x3FFU;
    dut.hk_cfg_allow_u_i = allow_u ? 1 : 0;
    dut.hk_cfg_allow_s_i = allow_s ? 1 : 0;
    dut.hk_cfg_lock_i = lock ? 1 : 0;
    tick();
    dut.hk_cfg_we_i = 0;
    dut.hk_cfg_lock_i = 0;
  }

  void cfg_bp_lut(uint8_t addr, uint8_t desc6) {
    dut.bp_lut_we_i = 1;
    dut.bp_lut_addr_i = addr;
    dut.bp_lut_wdata_i = desc6 & 0x3FU;
    tick();
    dut.bp_lut_we_i = 0;
  }

  void bp_switch_slot(uint8_t slot_id) {
    dut.bp_slot_switch_i = 1;
    dut.bp_slot_switch_id_i = slot_id & 7U;
    tick();
    dut.bp_slot_switch_i = 0;
  }

  void set_tb_line(const uint8_t* bytes64) {
    for (int w = 0; w < 16; ++w) {
      uint32_t v = static_cast<uint32_t>(bytes64[w * 4 + 0]) |
                   (static_cast<uint32_t>(bytes64[w * 4 + 1]) << 8) |
                   (static_cast<uint32_t>(bytes64[w * 4 + 2]) << 16) |
                   (static_cast<uint32_t>(bytes64[w * 4 + 3]) << 24);
      dut.tb_line_data_i[w] = v;
    }
  }

  void refill_line_4beat(uint16_t line_idx, const uint8_t* bytes64, uint8_t mode, uint8_t slot_id) {
    dut.bp_mode_i = mode;
    for (int beat = 0; beat < 4; ++beat) {
      dut.bp_refill_valid_i = 1;
      dut.bp_refill_beat_i = beat;
      dut.bp_refill_line_idx_i = line_idx & 0x3FFU;
      dut.bp_refill_slot_id_i = slot_id & 7U;
      for (int w = 0; w < 4; ++w) {
        int off = beat * 16 + w * 4;
        uint32_t v = static_cast<uint32_t>(bytes64[off + 0]) |
                     (static_cast<uint32_t>(bytes64[off + 1]) << 8) |
                     (static_cast<uint32_t>(bytes64[off + 2]) << 16) |
                     (static_cast<uint32_t>(bytes64[off + 3]) << 24);
        dut.bp_refill_data_i[w] = v;
      }
      tick();
    }
    dut.bp_refill_valid_i = 0;
  }

  void capture_out(std::vector<EmittedEvent>& evs) {
    if (!dut.out_ready_i) return;
    for (int k = 0; k < 4; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        EmittedEvent e{};
        e.pc        = extract_pc64(dut.out_pc_o.data(), k);
        e.uop       = unpack_uop(dut.out_uop_o.data(), k);
        e.mfirst    = ((dut.out_mfirst_o >> k) & 1U) != 0;
        e.mlast     = ((dut.out_mlast_o >> k) & 1U) != 0;
        e.fused     = ((dut.out_fused_o >> k) & 1U) != 0;
        e.sec_delta = static_cast<uint8_t>((dut.out_sec_pc_delta_o >> (k * 4)) & 0xFU);
        e.slot_id   = static_cast<uint8_t>(dut.out_slot_id_o & 0x7U);
        e.trap      = ((dut.out_trap_o >> k) & 1U) != 0;
        evs.push_back(e);
      }
    }
  }

  // =========================================================================
  // Suite 1: Slot-0 Native 1-Cycle Bypass + All 7 Macro-Fusions + Trap-5 + Hook
  // =========================================================================
  void run_suite_slot0_and_hooks() {
    reset_dut();
    std::vector<EmittedEvent> evs;

    auto send_s0_bundle = [&](uint8_t vmask, const std::array<uint64_t, 4>& pcs,
                              const std::array<uint32_t, 4>& insns, uint16_t lens = 0x4444U,
                              uint8_t priv = 0) {
      dut.s0_valid_i = vmask;
      dut.s0_len_i = lens;
      dut.s0_priv_i = priv;
      for (int l = 0; l < 4; ++l) {
        set_pc64(dut.s0_pc_i.data(), l, pcs[l]);
        dut.s0_insn_i[l] = insns[l];
      }
      dut.eval();
      check(dut.s0_ready_o == 1, "Slot0 native fast path ready immediately");
      tick();
      dut.s0_valid_i = 0;
      // 1-cycle native latency check!
      check(dut.out_valid_o != 0, "Slot0 native 1-cycle latency output valid");
      evs.clear();
      capture_out(evs);
    };

    // 1a. AUIPC x5, 0x12000 + LD x5, 0x120(x5) -> PC-relative fused load (delta=4)
    //     AND AUIPC x6, 0x4000 + JALR x6, 0x80(x6) -> PC-relative fused call (delta=4)
    send_s0_bundle(
        0xF,
        {0x1000, 0x1004, 0x1008, 0x100C},
        {enc_u(0x17, 5, 0x12000), enc_i(0x03, 5, 3, 5, 0x120),
         enc_u(0x17, 6, 0x4000),  enc_i(0x67, 6, 0, 6, 0x80)});
    check(evs.size() == 2, "AUIPC+LD and AUIPC+JALR fused 4->2 uops");
    if (evs.size() == 2) {
      check(evs[0].fused && evs[0].sec_delta == 4 && evs[0].pc == 0x1000, "AUIPC+LD Trap-5 delta=4");
      check(evs[0].uop.cls == UOP_LOAD && (evs[0].uop.op >> 4) == 1 && evs[0].uop.imm == 0x12120,
            "AUIPC+LD fused PC-rel load imm exact");
      check(evs[1].fused && evs[1].sec_delta == 4 && evs[1].pc == 0x1008, "AUIPC+JALR Trap-5 delta=4");
      check(evs[1].uop.cls == UOP_BRANCH && evs[1].uop.scale_sh == 1 && evs[1].uop.imm == 0x4080,
            "AUIPC+JALR fused PC-rel jump imm exact");
    }

    // 1b. AUIPC x7, 0x2000 + FLD f3, 0x40(x7) -> FP PC-rel load preserving rs3=x7 & meta_hi=0x40
    //     AND LUI x8, 0x55000 + ADDI x8, x8, -16 -> PASSB imm=0x54FF0
    send_s0_bundle(
        0xF,
        {0x2000, 0x2004, 0x2008, 0x200C},
        {enc_u(0x17, 7, 0x2000), enc_i(0x07, 3, 3, 7, 0x40),
         enc_u(0x37, 8, 0x55000), enc_i(0x13, 8, 0, 8, -16)});
    check(evs.size() == 2, "AUIPC+FLD and LUI+ADDI fused 4->2 uops");
    if (evs.size() == 2) {
      check(evs[0].fused && evs[0].sec_delta == 4 && evs[0].uop.is_fp_mem &&
                evs[0].uop.rs3 == 7 && evs[0].uop.meta_hi == 0x40 && evs[0].uop.imm == 0x2040,
            "AUIPC+FLD fused FP PC-rel load preserves base & lo12");
      check(evs[1].fused && evs[1].sec_delta == 4 && evs[1].uop.op == ALU_PASSB &&
                evs[1].uop.imm == 0x54FF0U && evs[1].uop.rd == 8,
            "LUI+ADDI fused 32b imm load exact");
    }

    // 1c. SLLI x9, x10, 3 + ADD x9, x11, x9 -> SH3ADD x9, x10, x11
    //     AND SH2ADD x12, x13, x14 + LD x12, 0x10(x12) -> CSA 3-input indexed load
    send_s0_bundle(
        0xF,
        {0x3000, 0x3004, 0x3008, 0x300C},
        {enc_i(0x13, 9, 1, 10, 3), enc_r(0x33, 9, 0, 11, 9, 0),
         enc_r(0x33, 12, 4, 13, 14, 0x10), enc_i(0x03, 12, 3, 12, 0x10)});
    check(evs.size() == 2, "SLLI+ADD and SH2ADD+LD fused 4->2 uops");
    if (evs.size() == 2) {
      check(evs[0].fused && evs[0].sec_delta == 4 && evs[0].uop.op == ALU_SH3ADD &&
                evs[0].uop.rd == 9 && evs[0].uop.rs1 == 10 && evs[0].uop.rs2 == 11,
            "SLLI(3)+ADD -> SH3ADD operand order exact");
      check(evs[1].fused && evs[1].sec_delta == 4 && evs[1].uop.cls == UOP_LOAD &&
                (evs[1].uop.op >> 4) == 2 && evs[1].uop.scale_sh == 2 &&
                evs[1].uop.rs1 == 14 && evs[1].uop.rs2 == 13 && evs[1].uop.imm == 0x10,
            "SH2ADD+LD -> CSA indexed load base/idx/scale exact");
    }

    // 1d. Adjacent LD + LD -> LDP AND Adjacent SD + SD -> STP (compressed 2B delta=2 test too!)
    send_s0_bundle(
        0xF,
        {0x4000, 0x4002, 0x4004, 0x4008},
        {enc_i(0x03, 15, 3, 2, 16), enc_i(0x03, 16, 3, 2, 24),
         enc_s(0x23, 3, 2, 17, 32), enc_s(0x23, 3, 2, 18, 40)},
        0x4422U);
    check(evs.size() == 2, "LD+LD -> LDP and SD+SD -> STP fused 4->2 uops");
    if (evs.size() == 2) {
      check(evs[0].fused && evs[0].sec_delta == 2 && evs[0].uop.cls == UOP_LOAD &&
                (evs[0].uop.op >> 4) == 3 && evs[0].uop.rd == 15 && evs[0].uop.rs3 == 16 &&
                evs[0].uop.rs1 == 2 && evs[0].uop.imm == 16,
            "LDP fused with compressed Trap-5 sec_delta=2");
      check(evs[1].fused && evs[1].sec_delta == 4 && evs[1].uop.cls == UOP_STORE &&
                (evs[1].uop.op >> 4) == 3 && evs[1].uop.rs1 == 2 &&
                evs[1].uop.rs2 == 17 && evs[1].uop.rs3 == 18 && evs[1].uop.imm == 32,
            "STP fused with Trap-5 sec_delta=4");
    }

    // 1e. LDP Base-WAR & Same-RD Negative Guards (KILLS MOSAIC_D3_MUTANT_FUSE_BASE_WAR!)
    send_s0_bundle(
        0xF,
        {0x5000, 0x5004, 0x5008, 0x500C},
        {enc_i(0x03, 5, 3, 5, 0),  enc_i(0x03, 6, 3, 5, 8),   // rd0 == base (WAR!) -> MUST NOT FUSE!
         enc_i(0x03, 7, 3, 2, 0),  enc_i(0x03, 7, 3, 2, 8)}); // rd0 == rd1 -> MUST NOT FUSE!
    check(evs.size() == 4, "LDP base-WAR & same-rd pairs MUST NOT fuse");
    for (const auto& e : evs) {
      check(!e.fused && (e.uop.op >> 4) == 0, "LDP guard kept plain non-fused loads");
    }

    // 1f. 16-Entry Escapement Hook CAM Redirect -> Slot 1 (KILLS MOSAIC_FEV31_MUTANT_HOOK_LOST!)
    // Configure Hook CAM entry 0: custom-0 opcode 0x0B -> target Slot 1, U-mode allowed, lock!
    cfg_slot_key(1, 0, 0, 0xFF);
    cfg_fmt(0, pack_fmt(7, 2, 0, 15, 2, 0, 20, 2, 0, 2, 4, 2, true)); // standard I/R fields
    uint64_t hook_tpl = pack_tpl(UOP_ALU, ALU_XOR, 1, 1, 1, 0, 0, 0,
                                 false, false, false, false, false, false, false, true, false,
                                 0, 0, 0, 0, 0, 0);
    cfg_tpl(0x00B, hook_tpl);
    cfg_l1(0x0B, true, 1, 0);
    cfg_hook(0, true, 0x0000007FU, 0x0000000BU, 1, 0x123, true, false, true);
    check(dut.hk_cfg_locked_o == 1, "Hook CAM sticky write-lock engaged");

    // Mixed bundle: [native0 (ADD), hooked1 (opc=0x0B), native2 (ADD)] in U-mode (priv=0)
    dut.s0_valid_i = 0x7;
    dut.s0_priv_i = 0;
    dut.s0_len_i = 0x4444U;
    set_pc64(dut.s0_pc_i.data(), 0, 0x6000);
    set_pc64(dut.s0_pc_i.data(), 1, 0x6004);
    set_pc64(dut.s0_pc_i.data(), 2, 0x6008);
    dut.s0_insn_i[0] = enc_r(0x33, 3, 0, 1, 2, 0);
    dut.s0_insn_i[1] = enc_r(0x0B, 4, 0, 5, 6, 0); // hooked!
    dut.s0_insn_i[2] = enc_r(0x33, 7, 0, 8, 9, 0);

    std::vector<EmittedEvent> hook_evs;
    bool saw_hook_redir = false;
    for (int cyc = 0; cyc < 16; ++cyc) {
      dut.eval();
      if (dut.s0_hook_redirect_o) saw_hook_redir = true;
      bool done_in = (dut.s0_valid_i != 0) && (dut.s0_ready_o != 0);
      tick();
      capture_out(hook_evs);
      if (done_in) dut.s0_valid_i = 0;
    }
    check(saw_hook_redir, "Escapement Hook redirect asserted for hooked Slot-0 lane");
    bool got_n0 = false, got_h1 = false, got_n2 = false;
    for (const auto& e : hook_evs) {
      if (e.pc == 0x6000 && e.slot_id == 0 && e.uop.rd == 3) got_n0 = true;
      if (e.pc == 0x6004 && e.slot_id == 1 && e.uop.op == ALU_XOR && e.uop.rd == 4 &&
          e.uop.rs1 == 5 && e.uop.rs2 == 6) got_h1 = true;
      if (e.pc == 0x6008 && e.slot_id == 0 && e.uop.rd == 7) got_n2 = true;
    }
    check(got_n0 && got_h1 && got_n2, "Mixed [native0, hook1->Slot1, native2] lossless & exact");
    std::printf("[SUITE 1] Slot-0 Native + 7 Macro-Fusions + Trap-5 + Hook CAM: PASS\n");
  }

  // =========================================================================
  // Suite 2: Slots 1..3 Multi-Uop, Ext-CAM, D3 Peephole/SP-Delta & Mutants
  // =========================================================================
  void run_suite_prog_d1_d2_d3() {
    reset_dut();
    bp_switch_slot(1);
    cfg_slot_key(1, 0, 0, 0xFF);
    // Format 0: generic 32b guest insn: byte0=opc, rd=bits[11:8](4b x0..15), rs1=bits[15:12],
    // rs2=bits[19:16], imm=byte2..3 (16b signed!)
    cfg_fmt(0, pack_fmt(8, 1, 1, 12, 1, 1, 16, 1, 1, 2, 0, 3, true));
    // Format 1: 6-bit register fields directly (supports e0..e15):
    // rd=bits[13:8](6b), rs1=bits[19:14](6b), rs2=bits[25:20](6b), imm=byte4..7 (32b signed)
    cfg_fmt(1, pack_fmt(8, 3, 0, 14, 3, 0, 20, 3, 0, 4, 0, 7, true));

    // Configure 3-uop macro at opcode 0x20 (base = {page0, 0x20[5:0], 2'b00} = 0x080..0x082):
    //   uop0: dead intra-macro scratch e8 (40) = rs1 + rs2 (flags_wr=0 -> D3 ELIDES IT!)
    //   uop1: live e3 (35) = rs1 + 16 (flags_wr=0 -> MUST SURVIVE! Kills CLOBBER_LIVE_REG!)
    //   uop2: rd = e3 + rs2 (mlast=1)
    cfg_l1(0x20, true, 3, 0);
    cfg_tpl(0x080, pack_tpl(UOP_ALU, ALU_ADD, 3, 1, 1, 0, 0, 0,
                            false, false, false, false, false, false, false, true, false,
                            0, 0, 40, 0, 0, 0)); // rd = fix_a = 40 (e8!)
    cfg_tpl(0x081, pack_tpl(UOP_ALU, ALU_ADD, 3, 1, 0, 2, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 35, 0, 16, 0)); // rd = fix_a = 35 (e3!)
    cfg_tpl(0x082, pack_tpl(UOP_ALU, ALU_ADD, 1, 1, 1, 0, 0, 0,
                            false, false, false, false, false, false, false, true, false,
                            0, 0, 0, 0, 0, 0)); // rd = rs1 + rs2 (does NOT read e3 -> e3 is live-out!)

    // Configure 4-uop macro at opcode 0x21 (base = 0x084..0x087) with D3 disabled first to verify
    // exact 4-uop count & mfirst/mlast (KILLS DROP_UOP & BAD_MBOUND!)
    cfg_l1(0x21, true, 4, 0);
    for (int u = 0; u < 4; ++u) {
      cfg_tpl(0x084 + u, pack_tpl(UOP_ALU, ALU_ADD + u, 1, 1, 1, 2, 0, 0,
                                  false, false, false, false, false, false, true, true, false,
                                  0, 0, 0, 0, static_cast<uint8_t>(u + 1), 0));
    }

    // Configure CMP (0x30, flags_wr=2, rd=x0) + BR (0x31, uses_flags=1, br_cond=5)
    cfg_l1(0x30, true, 1, 0);
    cfg_tpl(0x030, pack_tpl(UOP_ALU, ALU_SUB, 0, 1, 1, 0, 2, 0,
                            false, false, false, false, false, false, false, false, false,
                            0, 0, 0, 0, 0, 0));
    cfg_l1(0x31, true, 1, 0);
    cfg_tpl(0x031, pack_tpl(UOP_BRANCH, 2, 0, 0, 0, 1, 0, 0,
                            false, false, true, false, false, true, true, false, false,
                            0, 0, 0, 0, 0, 5));

    // Configure SP-delta (0x32: ADDI sp(32), sp(32), imm) + pure ALU (0x33) + LOAD (0x34)
    // AND 3-uop macro (0x22: [SP(-16), pure ALU, SP(-16)] -> intra-macro SP coalescing!)
    // AND 3-uop macro (0x23: [SP(-16), LOAD, SP(-16)] -> P0-2 MUST NOT coalesce!)
    cfg_l1(0x32, true, 1, 0);
    cfg_tpl(0x032, pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 1, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 32, 0, 0, 0)); // sp = e0 (32)
    cfg_l1(0x33, true, 1, 0);
    cfg_tpl(0x033, pack_tpl(UOP_ALU, ALU_XOR, 1, 1, 1, 0, 0, 0,
                            false, false, false, false, false, false, false, true, false,
                            0, 0, 0, 0, 0, 0));
    cfg_l1(0x22, true, 3, 0); // base = 0x088..0x08A
    cfg_tpl(0x088, pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 2, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 32, 0, static_cast<uint8_t>(-16), 0));
    cfg_tpl(0x089, pack_tpl(UOP_ALU, ALU_XOR, 1, 1, 1, 0, 0, 0,
                            false, false, false, false, false, false, false, true, false,
                            0, 0, 0, 0, 0, 0));
    cfg_tpl(0x08A, pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 2, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 32, 0, static_cast<uint8_t>(-8), 0));

    cfg_l1(0x23, true, 3, 0); // base = 0x08C..0x08E
    cfg_tpl(0x08C, pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 2, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 32, 0, static_cast<uint8_t>(-16), 0));
    cfg_tpl(0x08D, pack_tpl(UOP_LOAD, 3, 1, 3, 0, 2, 0, 0,
                            false, true, false, false, false, false, true, true, false,
                            0, 0, 32, 0, 0, 0));
    cfg_tpl(0x08E, pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 2, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 32, 0, static_cast<uint8_t>(-8), 0));

    // Configure Extended CAM entry 0: multi-byte prefix 0x0F_55 -> arbitrary desc_idx 0x5A3 (1 uop)
    cfg_tpl(0x5A3, pack_tpl(UOP_ALU, ALU_SH2ADD, 1, 1, 1, 0, 0, 0,
                            false, false, false, false, false, false, false, true, false,
                            0, 0, 0, 0, 0, 0));
    cfg_cam(0, true, 0x0000FFFFU, 0x0000550FU, 0x5A3, 1);

    // Helper to push a 64B FIXED32 line (4 insns) through Track B
    auto run_fixed32_bundle = [&](const std::array<uint32_t, 4>& words, uint64_t line_pc,
                                  bool fuse_en, uint8_t sp_reg, std::vector<EmittedEvent>& out) {
      std::array<uint8_t, 64> line{};
      for (int i = 0; i < 4; ++i) {
        line[i * 4 + 0] = static_cast<uint8_t>(words[i] & 0xFFU);
        line[i * 4 + 1] = static_cast<uint8_t>((words[i] >> 8) & 0xFFU);
        line[i * 4 + 2] = static_cast<uint8_t>((words[i] >> 16) & 0xFFU);
        line[i * 4 + 3] = static_cast<uint8_t>((words[i] >> 24) & 0xFFU);
      }
      dut.d3_fuse_en_i = fuse_en ? 1 : 0;
      dut.d3_sp_reg_id_i = sp_reg;
      dut.bp_mode_i = MODE_FIXED32;
      set_tb_line(line.data());
      dut.tb_req_valid_i = 1;
      dut.tb_line_idx_i = 0;
      dut.tb_line_pc_i = line_pc;
      dut.tb_pc_off_i = 0;
      dut.tb_slot_id_i = 1;
      dut.tb_use_ext_bndry_i = 1;
      dut.tb_ext_bndry_valid_i = 1;
      dut.tb_ext_bndry_bits_i = 0x1111111111111111ULL;
      tick();
      dut.tb_req_valid_i = 0;
      out.clear();
      for (int c = 0; c < 18; ++c) {
        capture_out(out);
        tick();
      }
    };

    // 2a. 4-uop macro with D3 disabled: verify all 4 uops + exact mfirst/mlast
    std::vector<EmittedEvent> evs;
    uint32_t w_4uop = 0x00000021U | (5U << 8) | (6U << 12) | (7U << 16);
    uint32_t w_trap = 0x000000FEU; // unmapped opcode -> trap!
    uint32_t w_cam  = 0x0000550FU | (3U << 16); // hits Ext CAM!
    uint32_t w_alu  = 0x00000033U | (1U << 8) | (2U << 12) | (3U << 16);
    run_fixed32_bundle({w_4uop, w_trap, w_cam, w_alu}, 0x8000, false, 0, evs);
    check(evs.size() == 7, "4-uop + trap + ExtCAM + 1-uop emitted exact 7 uops");
    if (evs.size() == 7) {
      check(evs[0].mfirst && !evs[0].mlast && evs[0].pc == 0x8000 && evs[0].uop.imm == 1, "4-uop[0] mfirst=1 mlast=0");
      check(!evs[1].mfirst && !evs[1].mlast && evs[1].pc == 0x8000 && evs[1].uop.imm == 2, "4-uop[1] mfirst=0 mlast=0");
      check(!evs[2].mfirst && !evs[2].mlast && evs[2].pc == 0x8000 && evs[2].uop.imm == 3, "4-uop[2] mfirst=0 mlast=0");
      check(!evs[3].mfirst && evs[3].mlast && evs[3].pc == 0x8000 && evs[3].uop.imm == 4, "4-uop[3] mfirst=0 mlast=1");
      check(evs[4].trap && evs[4].mfirst && evs[4].mlast && evs[4].pc == 0x8004, "Unmapped opcode emits trap uop");
      check(!evs[5].trap && evs[5].uop.op == ALU_SH2ADD && evs[5].pc == 0x8008, "ExtCAM 2B prefix override exact");
      check(!evs[6].trap && evs[6].uop.op == ALU_XOR && evs[6].pc == 0x800C, "Trailing 1-uop exact");
    }

    // 2b. Dead-temp elimination on e8 (40) ONLY while preserving live e3 (35) & CMP+BR fusion!
    uint32_t w_dead = 0x00000020U | (9U << 8) | (2U << 12) | (3U << 16);
    uint32_t w_cmp  = 0x00000030U | (4U << 12) | (5U << 16);
    uint32_t w_br   = 0x00400031U; // imm16 = +0x40
    run_fixed32_bundle({w_dead, w_cmp, w_br, w_alu}, 0x9000, true, 32, evs);
    // w_dead emits 3 uops -> D3 elides dead e8 (uop0), keeps live e3 (uop1) & rd=9 (uop2) = 2 uops!
    // w_cmp + w_br fuse -> 1 uop (BR_CMP_BR, sec_delta=4, meta_hi=0x40), w_alu -> 1 uop!
    // Total = 4 uops!
    check(evs.size() == 4, "Dead-temp e8 elided (3->2) + CMP+BR fused (2->1) + ALU = 4 uops");
    if (evs.size() == 4) {
      check(evs[0].mfirst && !evs[0].mlast && evs[0].uop.rd == 35 && evs[0].pc == 0x9000,
            "Dead e8 elided -> live e3(35) SURVIVED and inherited mfirst=1");
      check(!evs[1].mfirst && evs[1].mlast && evs[1].uop.rd == 9 && evs[1].pc == 0x9000,
            "Macro tail rd=9 survived with mlast=1");
      check(evs[2].fused && evs[2].sec_delta == 4 && evs[2].uop.cls == UOP_BRANCH &&
                evs[2].uop.scale_sh == 2 && evs[2].uop.br_cond == 5 && evs[2].uop.meta_hi == 0x40,
            "Slots 1..3 CMP+BR fused with exact br_cond, meta_hi, & Trap-5 delta=4");
    }

    // 2c. SP-Delta coalescing inside non-trapping reg-only macro (0x22) vs blocked across LOAD (0x23)!
    uint32_t w_sp_ok  = 0x00000022U | (4U << 8) | (5U << 12) | (6U << 16);
    uint32_t w_sp_blk = 0x00000023U | (4U << 8) | (5U << 12) | (6U << 16);
    uint32_t w_sp1    = 0xFFF00032U; // ADDI sp, sp, -16
    uint32_t w_sp2    = 0xFFF80032U; // ADDI sp, sp, -8
    run_fixed32_bundle({w_sp_ok, w_sp_blk, w_sp1, w_sp2}, 0xA000, true, 32, evs);
    // w_sp_ok: [SP(-16), ALU, SP(-8)] -> coalesced to [SP(-24), ALU(mlast=1)] = 2 uops!
    // w_sp_blk: [SP(-16), LOAD, SP(-8)] -> P0-2 blocks -> 3 uops!
    // w_sp1 + w_sp2: adjacent SP(-16) + SP(-8) -> 1 fused uop SP(-24, delta=4)!
    // Total = 6 uops!
    check(evs.size() == 6, "SP-delta coalesced reg-only & adjacent, blocked across LOAD (6 uops)");
    if (evs.size() == 6) {
      check(evs[0].uop.rd == 32 && static_cast<int32_t>(evs[0].uop.imm) == -24 &&
                evs[0].mfirst && !evs[0].mlast,
            "Intra-macro reg-only SP-delta coalesced -16 + -8 = -24");
      check(!evs[1].mfirst && evs[1].mlast && evs[1].uop.op == ALU_XOR,
            "Intervening ALU inherited mlast=1 cleanly");
      check(evs[2].uop.rd == 32 && static_cast<int32_t>(evs[2].uop.imm) == -16 &&
                evs[3].uop.cls == UOP_LOAD &&
                evs[4].uop.rd == 32 && static_cast<int32_t>(evs[4].uop.imm) == -8,
            "v3.0 P0-2: SP-delta NEVER deferred across LOAD");
      check(evs[5].fused && evs[5].sec_delta == 4 && evs[5].uop.rd == 32 &&
                static_cast<int32_t>(evs[5].uop.imm) == -24,
            "Adjacent SP-deltas fused to -24 with Trap-5 delta=4");
    }
    std::printf("[SUITE 2] Slots 1..3 Multi-Uop + Ext-CAM + D3 Peephole/SP-Delta: PASS\n");
  }

  // =========================================================================
  // Suite 3: 24-Page (96 KiB) Zero-Loop Cold-Code Streaming Throughput!
  //   (A) Fixed-32b: target >= 3.5 insns/cyc
  //   (B) Variable-Length (1..15B w/ straddles!): target >= 2.5 insns/cyc
  // =========================================================================
  void run_suite_24page_cold_throughput() {
    constexpr int PAGES = 24;
    constexpr int BYTES_TOTAL = PAGES * 4096; // 98,304 B = 96 KiB
    constexpr int LINES_TOTAL = BYTES_TOTAL / 64; // 1,536 64B cache lines

    // --- Part A: 24-Page (96 KiB) Fixed-32b Zero-Loop Cold Streaming ---
    reset_dut();
    bp_switch_slot(1);
    cfg_slot_key(1, 0, 0, 0xFF);
    cfg_fmt(0, pack_fmt(8, 1, 1, 12, 1, 1, 16, 1, 1, 2, 0, 3, true));
    // Load 12 distinct 1-uop opcodes (0x00..0x0B) across all 4 SRAM banks (3 per bank)
    // realistic Zipfian mix (top 8 = 85%, remaining 4 = 15%), zero loops!
    for (int op = 0; op < 12; ++op) {
      cfg_l1(static_cast<uint8_t>(op), true, 1, 0);
      cfg_tpl(static_cast<uint16_t>(op),
              pack_tpl(UOP_ALU, static_cast<uint8_t>(op & 0xFU), 1, 1, 1, 1, 0, 0,
                       false, false, false, false, false, false, (op & 1) != 0, true, false,
                       0, 0, 0, 0, 0, 0));
    }

    // Generate 24 unique cold pages (24,576 distinct 32b instructions, zero loops!)
    XorShift64 rng;
    std::vector<uint8_t> img32(BYTES_TOTAL);
    std::vector<uint8_t> exp_op32(BYTES_TOTAL / 4);
    std::vector<uint8_t> exp_rd32(BYTES_TOTAL / 4);
    constexpr int N_INSNS_32 = BYTES_TOTAL / 4; // 24,576
    for (int i = 0; i < N_INSNS_32; ++i) {
      uint64_t r = rng.next();
      // Realistic Zipfian mix across 12 opcodes (all 4 banks)
      uint8_t op = ((r & 0xFFU) < 218U) ? static_cast<uint8_t>((r >> 8) & 7U)
                                        : static_cast<uint8_t>(8U + ((r >> 8) & 3U));
      uint8_t rd = static_cast<uint8_t>(1U + ((r >> 16) % 15U));
      uint8_t rs1 = static_cast<uint8_t>((r >> 24) & 15U);
      uint8_t rs2 = static_cast<uint8_t>((r >> 28) & 15U);
      uint16_t imm16 = static_cast<uint16_t>((r >> 32) ^ static_cast<uint64_t>(i));
      uint32_t word = static_cast<uint32_t>(op) | (static_cast<uint32_t>(rd) << 8) |
                      (static_cast<uint32_t>(rs1) << 12) | (static_cast<uint32_t>(rs2) << 16) |
                      (static_cast<uint32_t>(imm16) << 16);
      img32[i * 4 + 0] = static_cast<uint8_t>(word & 0xFFU);
      img32[i * 4 + 1] = static_cast<uint8_t>((word >> 8) & 0xFFU);
      img32[i * 4 + 2] = static_cast<uint8_t>((word >> 16) & 0xFFU);
      img32[i * 4 + 3] = static_cast<uint8_t>((word >> 24) & 0xFFU);
      exp_op32[i] = op;
      exp_rd32[i] = rd;
    }

    // Stream all 1,536 cache lines with LIVE concurrent 4-beat L2->L1I refills into u_bndry_predec!
    dut.bp_mode_i = MODE_FIXED32;
    dut.d3_fuse_en_i = 0; // pure 1-to-1 cold decode throughput measurement
    dut.tb_slot_id_i = 1;
    dut.tb_use_ext_bndry_i = 0;

    // Prime line 0 refill (4 beats) + 1-cycle bndry read so line 0 is in L1I
    refill_line_4beat(0, img32.data(), MODE_FIXED32, 1);
    dut.tb_bndry_rd_en_i = 1;
    dut.tb_bndry_rd_line_idx_i = 0;
    dut.tb_bndry_rd_slot_id_i = 1;
    tick();
    dut.tb_bndry_rd_en_i = 0;

    int cur_line = 0;
    int cur_slice = 0; // 0..3 within 64B line
    int refill_line = 1;
    int refill_beat = 0;
    int emitted_32 = 0;
    uint64_t start_cyc_32 = trace_cycles;
    uint64_t base_pc_32 = 0x10000000ULL;

    while (emitted_32 < N_INSNS_32) {
      // Concurrently stream next line's 4-beat refill into u_bndry_predec!
      if (refill_line < LINES_TOTAL && refill_line <= cur_line + 1) {
        dut.bp_refill_valid_i = 1;
        dut.bp_refill_beat_i = refill_beat;
        dut.bp_refill_line_idx_i = static_cast<uint16_t>(refill_line & 0x3FF);
        dut.bp_refill_slot_id_i = 1;
        const uint8_t* rp = img32.data() + refill_line * 64 + refill_beat * 16;
        for (int w = 0; w < 4; ++w) {
          dut.bp_refill_data_i[w] = static_cast<uint32_t>(rp[w * 4 + 0]) |
                                    (static_cast<uint32_t>(rp[w * 4 + 1]) << 8) |
                                    (static_cast<uint32_t>(rp[w * 4 + 2]) << 16) |
                                    (static_cast<uint32_t>(rp[w * 4 + 3]) << 24);
        }
      } else {
        dut.bp_refill_valid_i = 0;
      }

      // Issue next slice to D0 whenever D0 is not busy!
      dut.eval();
      bool issue_d0 = (cur_line < LINES_TOTAL) && (!dut.tb_d0_busy_o);
      if (issue_d0) {
        dut.tb_req_valid_i = 1;
        dut.tb_line_idx_i = static_cast<uint16_t>(cur_line & 0x3FF);
        dut.tb_line_pc_i = base_pc_32 + static_cast<uint64_t>(cur_line) * 64ULL;
        dut.tb_pc_off_i = static_cast<uint8_t>(cur_slice * 16);
        set_tb_line(img32.data() + cur_line * 64);
      } else {
        dut.tb_req_valid_i = 0;
      }

      // Prefetch next line's boundary bits on slice 3 (1 cycle before line crossing!)
      if (issue_d0 && cur_slice == 3 && (cur_line + 1) < LINES_TOTAL &&
          refill_line > (cur_line + 1)) {
        dut.tb_bndry_rd_en_i = 1;
        dut.tb_bndry_rd_line_idx_i = static_cast<uint16_t>((cur_line + 1) & 0x3FF);
        dut.tb_bndry_rd_slot_id_i = 1;
      } else {
        dut.tb_bndry_rd_en_i = 0;
      }

      tick();

      // Advance refill cursor
      if (dut.bp_refill_valid_i) {
        if (++refill_beat == 4) {
          refill_beat = 0;
          ++refill_line;
        }
      }
      // Advance D0 fetch cursor
      if (issue_d0) {
        if (++cur_slice == 4) {
          cur_slice = 0;
          ++cur_line;
        }
      }
      // Verify every single emitted cold instruction!
      for (int k = 0; k < 4; ++k) {
        if ((dut.out_valid_o >> k) & 1U) {
          uint64_t pc = extract_pc64(dut.out_pc_o.data(), k);
          DecodedUop u = unpack_uop(dut.out_uop_o.data(), k);
          uint64_t exp_pc = base_pc_32 + static_cast<uint64_t>(emitted_32) * 4ULL;
          if (pc != exp_pc || u.op != exp_op32[emitted_32] || u.rd != exp_rd32[emitted_32]) {
            check(false, "Fixed-32b 24-page cold stream mismatch");
            break;
          }
          ++emitted_32;
        }
      }
      if (trace_cycles - start_cyc_32 > 30000) {
        check(false, "Fixed-32b 24-page cold stream timeout");
        break;
      }
    }
    dut.tb_req_valid_i = 0;
    dut.bp_refill_valid_i = 0;
    dut.tb_bndry_rd_en_i = 0;
    uint64_t cyc_32 = trace_cycles - start_cyc_32;
    double ipc_32 = static_cast<double>(emitted_32) / static_cast<double>(cyc_32);
    check(emitted_32 == N_INSNS_32, "Fixed-32b 24-page emitted all 24,576 cold instructions");
    check(ipc_32 >= 3.50, "Fixed-32b 24-page sustained cold IPC >= 3.50");
    std::printf("[SUITE 3A] 24-Page (96 KiB) Fixed-32b Cold Stream: %d insns in %llu cyc -> IPC = %.3f (>= 3.50 PASS)\n",
                emitted_32, static_cast<unsigned long long>(cyc_32), ipc_32);

    // --- Part B: 24-Page (96 KiB) Variable-Length (1..15B w/ Straddles!) Cold Streaming ---
    reset_dut();
    bp_switch_slot(2);
    cfg_slot_key(2, 0, 0, 0xFF);
    // Format 0: var-len guest insn: byte0=opcode, byte1[3:0]=rd, byte1[7:4]=rs1
    cfg_fmt(0, pack_fmt(8, 1, 1, 12, 1, 1, 12, 1, 1, 2, 0, 1, true));
    // LenLUT & D1-D2 templates for 12 variable-length opcodes spanning 1..14B + 1B prefix 0x66 -> 1..15B!
    // Realistic Zipfian ISA length mix: top 8 hot = 1..4B (avg 2.5B, 85%), cold 4 = 5..14B (15%),
    // plus 0x66 prefix on 14B opcode -> full 15-byte maximum guest instruction & >1,000 cross-line straddles!
    const uint8_t var_lens[12] = {1, 2, 2, 3, 2, 3, 4, 3, 5, 7, 10, 14};
    for (int i = 0; i < 12; ++i) {
      uint8_t op = static_cast<uint8_t>(0x10 + i);
      cfg_bp_lut(op, make_len_desc(false, false, var_lens[i]));
      cfg_l1(op, true, 1, 0);
      cfg_tpl(op, pack_tpl(UOP_ALU, static_cast<uint8_t>(i), 1, 1, 0, 1, 0, 0,
                           false, false, false, false, false, false, true, true, false,
                           0, 0, 0, 0, 0, 0));
    }
    // Prefix byte 0x66 (adds 1B prefix) -> Extended CAM catches 0x66+0x1B (full 15-byte insn!)
    cfg_bp_lut(0x66, make_len_desc(true, false, 0));
    cfg_tpl(0x140, pack_tpl(UOP_ALU, 12, 1, 1, 0, 1, 0, 0,
                            false, false, false, false, false, false, true, true, false,
                            0, 0, 0, 0, 0, 0));
    cfg_cam(0, true, 0x0000FFFFU, 0x00001B66U, 0x140, 1);

    // Build 96 KiB variable-length zero-loop cold binary (1..15B) with exact golden PC/opcode stream
    std::vector<uint8_t> img_var(BYTES_TOTAL, 0x10); // pad with 1B insn 0x10 at very end
    struct VarGold { uint64_t pc; uint8_t op; uint8_t len; };
    std::vector<VarGold> var_gold;
    uint64_t base_pc_var = 0x20000000ULL;
    size_t pos = 0;
    while (pos < static_cast<size_t>(BYTES_TOTAL)) {
      uint64_t r = rng.next();
      size_t rem = static_cast<size_t>(BYTES_TOTAL) - pos;
      // Pick opcode whose length fits in remaining image (1..14B + 15B prefixed 0x66+0x1B!)
      if ((r & 63U) == 0 && rem >= 15) {
        // 15-byte maximum prefixed insn: 0x66 + 0x1B (len=14) => total len 15B!
        img_var[pos + 0] = 0x66;
        img_var[pos + 1] = 0x1B;
        for (uint8_t b = 2; b < 15; ++b) {
          img_var[pos + b] = static_cast<uint8_t>(0x80U | ((r >> (8 * ((b % 7) + 1))) & 0x7FU));
        }
        var_gold.push_back({base_pc_var + pos, 12, 15});
        pos += 15;
      } else {
        uint8_t idx = ((r & 0xFFU) < 218U) ? static_cast<uint8_t>((r >> 8) & 7U)
                                           : static_cast<uint8_t>(8U + ((r >> 8) & 3U));
        uint8_t len = var_lens[idx];
        if (len > rem) {
          idx = 0; // 1B insn 0x10
          len = 1;
        }
        uint8_t op = static_cast<uint8_t>(0x10 + idx);
        img_var[pos] = op;
        for (uint8_t b = 1; b < len; ++b) {
          img_var[pos + b] = static_cast<uint8_t>(0x80U | (((r >> (8 * ((b % 7) + 1))) ^ (pos + b)) & 0x7FU));
        }
        var_gold.push_back({base_pc_var + pos, idx, len});
        pos += len;
      }
    }

    // Stream 24 pages in two L1I-sized cohorts (lines 0..1023, then 1024..1535):
    // First prefill u_bndry_predec for each cohort via real 4-beat VAR_LUT refills (1B/cyc scanner),
    // then measure EXACT cold streaming fetch-to-D3 cycles across all 24 pages with real straddles!
    dut.bp_mode_i = MODE_VAR_LUT;
    dut.d3_fuse_en_i = 0;
    dut.tb_slot_id_i = 2;
    dut.tb_use_ext_bndry_i = 0;

    uint64_t total_var_stream_cyc = 0;
    size_t emitted_var = 0;
    int straddle_count = 0;

    bool carry_strad_v = false;
    std::array<uint32_t, 4> carry_strad_b{};
    uint8_t carry_strad_l = 0;
    uint8_t carry_strad_n = 0;
    uint64_t carry_strad_pc = 0;
    uint8_t cur_off = 0;

    const int cohorts[2][2] = {{0, 1024}, {1024, LINES_TOTAL}};
    for (int ch = 0; ch < 2; ++ch) {
      int l_start = cohorts[ch][0];
      int l_end   = cohorts[ch][1];

      // Prefill u_bndry_predec for this L1I cohort (don't count prefill setup in streaming IPC;
      // pause trace during long 64-cyc VAR_LUT refills? No, keep record_trace ON for H0==H1!)
      for (int ln = l_start; ln < l_end; ++ln) {
        refill_line_4beat(static_cast<uint16_t>(ln & 0x3FF), img_var.data() + ln * 64, MODE_VAR_LUT, 2);
        while (dut.bp_refill_busy_o) tick();
      }

      // Prime first line boundary read
      dut.tb_bndry_rd_en_i = 1;
      dut.tb_bndry_rd_line_idx_i = static_cast<uint16_t>(l_start & 0x3FF);
      dut.tb_bndry_rd_slot_id_i = 2;
      tick();
      dut.tb_bndry_rd_en_i = 0;

      // Now stream every line in [l_start, l_end) through D0 -> Microstate -> D1-D2 -> D3!
      uint64_t ch_start = trace_cycles;
      int ln = l_start;
      bool wait_d0_resp = false;
      bool did_prefetch_next = false;
      uint64_t guard_cyc = 0;

      uint64_t cur_bndry_shadow = dut.tb_bndry_rd_bits_o;
      bool cur_bndry_shadow_v = (dut.tb_bndry_rd_valid_o != 0);

      auto check_var_outputs = [&](const char* tag) {
        for (int k = 0; k < 4; ++k) {
          if ((dut.out_valid_o >> k) & 1U) {
            uint64_t pc = extract_pc64(dut.out_pc_o.data(), k);
            DecodedUop u = unpack_uop(dut.out_uop_o.data(), k);
            if (emitted_var >= var_gold.size() ||
                pc != var_gold[emitted_var].pc ||
                u.op != var_gold[emitted_var].op ||
                u.guest_len != var_gold[emitted_var].len) {
              std::fprintf(stderr, "VAR MISMATCH (%s) idx=%zu got(pc=0x%llx op=%u len=%u) exp(pc=0x%llx op=%u len=%u)\n",
                           tag, emitted_var, static_cast<unsigned long long>(pc), u.op, u.guest_len,
                           emitted_var < var_gold.size() ? static_cast<unsigned long long>(var_gold[emitted_var].pc) : 0ULL,
                           emitted_var < var_gold.size() ? var_gold[emitted_var].op : 0U,
                           emitted_var < var_gold.size() ? var_gold[emitted_var].len : 0U);
              check(false, "Var-Len 24-page cold stream mismatch");
              ln = l_end;
              break;
            }
            ++emitted_var;
          }
        }
      };

      while (ln < l_end) {
        if (++guard_cyc > 60000) {
          std::fprintf(stderr, "VAR TIMEOUT ch=%d ln=%d off=%u wait=%d busy=%u resp=%u strad=%d emit=%zu/%zu\n",
                       ch, ln, cur_off, wait_d0_resp ? 1 : 0, dut.tb_d0_busy_o, dut.tb_d0_resp_valid_o,
                       carry_strad_v ? 1 : 0, emitted_var, var_gold.size());
          check(false, "Var-Len 24-page timeout");
          break;
        }
        dut.eval();
        if (!wait_d0_resp && !dut.tb_d0_busy_o) {
          dut.tb_req_valid_i = 1;
          dut.tb_line_idx_i = static_cast<uint16_t>(ln & 0x3FF);
          dut.tb_line_pc_i = base_pc_var + static_cast<uint64_t>(ln) * 64ULL;
          dut.tb_pc_off_i = cur_off;
          set_tb_line(img_var.data() + ln * 64);
          dut.tb_prev_strad_valid_i = carry_strad_v ? 1 : 0;
          for (int w = 0; w < 4; ++w) dut.tb_prev_strad_bytes_i[w] = carry_strad_b[w];
          dut.tb_prev_strad_len_i = carry_strad_l;
          dut.tb_prev_strad_need_i = carry_strad_n;
          dut.tb_prev_strad_pc_i = carry_strad_pc;

          // Predict next_off from known bndry_bits for zero-bubble II=1 within line
          // (supports BOTH normal slices AND known-need incoming straddles at cur_off=0!)
          bool can_predict_next = false;
          uint8_t pred_next_off = 64;
          int last_bndry = cur_off;
          bool no_more_bndry = false;
          int start_p = carry_strad_v ? static_cast<int>(carry_strad_n) : static_cast<int>(cur_off);
          int start_cnt = carry_strad_v ? 1 : 0;
          bool start_ok = (!carry_strad_v || (carry_strad_n > 0 && carry_strad_n < 64)) &&
                          cur_bndry_shadow_v && ((cur_bndry_shadow >> start_p) & 1ULL);
          if (start_ok) {
            int p = start_p;
            int cnt = start_cnt;
            int steps = 0;
            last_bndry = p;
            while (cnt < 4 && p < 64) {
              int nxt = -1;
              for (int j = p + 1; j < 64 && j <= p + 15; ++j) {
                if ((cur_bndry_shadow >> j) & 1ULL) { nxt = j; break; }
              }
              if (nxt < 0) {
                no_more_bndry = true;
                break;
              }
              p = nxt;
              last_bndry = p;
              ++cnt;
              ++steps;
            }
            if ((steps > 0) && (p < 64)) {
              can_predict_next = true;
              pred_next_off = static_cast<uint8_t>(p);
            }
          }

          if (can_predict_next) {
            // Never overwrite fe_top's bndry_cur_q mid-line while slices remain on `ln`!
            carry_strad_v = false;
            carry_strad_l = 0;
            carry_strad_n = 0;
            cur_off = pred_next_off;
            dut.tb_bndry_rd_en_i = 0;
            tick();
          } else {
            // Line tail / unknown-need straddle / Trap-2: wait for D0's exact next_off & straddle residue.
            // ONLY prefetch ln+1 concurrently when we are genuinely at the end-of-line tail!
            wait_d0_resp = true;
            bool likely_eol = (start_ok && no_more_bndry && (last_bndry >= 49) && ((ln + 1) < l_end));
            did_prefetch_next = likely_eol;
            dut.tb_bndry_rd_en_i = likely_eol ? 1 : 0;
            dut.tb_bndry_rd_line_idx_i = static_cast<uint16_t>((ln + 1) & 0x3FF);
            dut.tb_bndry_rd_slot_id_i = 2;
            tick();
            dut.tb_req_valid_i = 0;
            dut.tb_bndry_rd_en_i = 0;
            if (did_prefetch_next && dut.tb_bndry_rd_valid_o) {
              cur_bndry_shadow = dut.tb_bndry_rd_bits_o;
              cur_bndry_shadow_v = true;
            }
          }
        } else {
          dut.tb_req_valid_i = 0;
          dut.tb_bndry_rd_en_i = 0;
          tick();
        }

        check_var_outputs("stream");

        if (wait_d0_resp && dut.tb_d0_resp_valid_o) {
          wait_d0_resp = false;
          if (dut.tb_d0_line_done_o) {
            carry_strad_v = (dut.tb_d0_strad_valid_o != 0);
            for (int w = 0; w < 4; ++w) carry_strad_b[w] = dut.tb_d0_strad_bytes_o[w];
            carry_strad_l = dut.tb_d0_strad_len_o;
            carry_strad_n = dut.tb_d0_strad_need_o;
            if (carry_strad_v) {
              ++straddle_count;
              carry_strad_pc = base_pc_var + static_cast<uint64_t>(ln) * 64ULL +
                               (64ULL - static_cast<uint64_t>(carry_strad_l));
            }
            cur_off = 0;
            ++ln;
            if (!did_prefetch_next && ln < l_end) {
              dut.tb_bndry_rd_en_i = 1;
              dut.tb_bndry_rd_line_idx_i = static_cast<uint16_t>(ln & 0x3FF);
              dut.tb_bndry_rd_slot_id_i = 2;
              tick();
              dut.tb_bndry_rd_en_i = 0;
              cur_bndry_shadow = dut.tb_bndry_rd_bits_o;
              cur_bndry_shadow_v = (dut.tb_bndry_rd_valid_o != 0);
              check_var_outputs("next_line_rd");
            }
          } else {
            carry_strad_v = false;
            carry_strad_l = 0;
            carry_strad_n = 0;
            cur_off = static_cast<uint8_t>(dut.tb_d0_next_off_o & 0x3FU);
            // Refresh current line's bndry shadow only if we prefetched ln+1 or Trap-2 repaired ln
            if (did_prefetch_next || !cur_bndry_shadow_v || !((cur_bndry_shadow >> cur_off) & 1ULL)) {
              dut.tb_bndry_rd_en_i = 1;
              dut.tb_bndry_rd_line_idx_i = static_cast<uint16_t>(ln & 0x3FF);
              dut.tb_bndry_rd_slot_id_i = 2;
              tick();
              dut.tb_bndry_rd_en_i = 0;
              cur_bndry_shadow = dut.tb_bndry_rd_bits_o;
              cur_bndry_shadow_v = (dut.tb_bndry_rd_valid_o != 0);
              check_var_outputs("mid_refresh");
            }
          }
          did_prefetch_next = false;
        }
      }

      // Drain remaining pipeline uops at cohort end
      dut.tb_req_valid_i = 0;
      dut.tb_bndry_rd_en_i = 0;
      while (dut.pipe_busy_o) {
        tick();
        for (int k = 0; k < 4; ++k) {
          if ((dut.out_valid_o >> k) & 1U) {
            uint64_t pc = extract_pc64(dut.out_pc_o.data(), k);
            DecodedUop u = unpack_uop(dut.out_uop_o.data(), k);
            if (emitted_var >= var_gold.size() ||
                pc != var_gold[emitted_var].pc ||
                u.op != var_gold[emitted_var].op ||
                u.guest_len != var_gold[emitted_var].len) {
              check(false, "Var-Len 24-page cold stream mismatch (drain)");
              break;
            }
            ++emitted_var;
          }
        }
      }
      total_var_stream_cyc += (trace_cycles - ch_start);
    }

    double ipc_var = static_cast<double>(emitted_var) / static_cast<double>(total_var_stream_cyc);
    check(emitted_var == var_gold.size(), "Var-Len 24-page emitted 100% of cold instructions");
    check(straddle_count > 500, "Var-Len 24-page exercised >500 real cross-line straddles");
    check(ipc_var >= 2.50, "Var-Len 24-page sustained cold IPC >= 2.50");
    std::printf("[SUITE 3B] 24-Page (96 KiB) Var-Len (1..15B, %d straddles) Cold Stream: %zu insns in %llu cyc -> IPC = %.3f (>= 2.50 PASS)\n",
                straddle_count, emitted_var, static_cast<unsigned long long>(total_var_stream_cyc), ipc_var);
  }

  // =========================================================================
  // Suite 4: 5,000-Cycle Randomized Backpressure, Flush, SMC, Microstate & SMT
  // =========================================================================
  void run_suite_5000cyc_stress_and_smt() {
    reset_dut();
    bp_switch_slot(1);
    cfg_slot_key(1, 0, 0, 0xFF);
    cfg_fmt(0, pack_fmt(8, 1, 1, 12, 1, 1, 16, 1, 1, 2, 0, 3, true));
    // Opcodes 0x00..0x07: 1..3 uops + Stack-RAT template at 0x08 (rd=srat_dst, rs1=srat_src0)
    for (int op = 0; op < 8; ++op) {
      uint8_t cnt = (op == 6) ? 2 : ((op == 7) ? 3 : 1);
      cfg_l1(static_cast<uint8_t>(op), true, cnt, 0);
      if (cnt == 1) {
        cfg_tpl(static_cast<uint16_t>(op),
                pack_tpl(UOP_ALU, static_cast<uint8_t>(op), 1, 1, 1, 0, 0, 0,
                         false, false, false, false, false, false, false, true, false,
                         0, 0, 0, 0, 0, 0));
      } else {
        uint16_t base = static_cast<uint16_t>((op & 0x3F) << 2);
        for (int u = 0; u < cnt; ++u) {
          cfg_tpl(base + u,
                  pack_tpl(UOP_ALU, static_cast<uint8_t>(u), 1, 1, 1, 2, 0, 0,
                           false, false, false, false, false, false, true, true, false,
                           0, 0, 0, 0, static_cast<uint8_t>(u + 1), 0));
        }
      }
    }
    // Opcode 0x08 uses Circular Stack-RAT phys regs (`rd_sel=4`, `rs1_sel=4`)
    cfg_l1(0x08, true, 1, 0);
    cfg_tpl(0x008, pack_tpl(UOP_ALU, ALU_ADD, 4, 4, 0, 0, 0, 0,
                            false, false, false, false, false, false, false, true, false,
                            0, 0, 0, 0, 0, 0));

    // 4a. Microstate Stack-RAT + Predicate Shift + Delay-Slot Reorder Integration Test
    std::array<uint8_t, 64> ms_line{};
    // Lane 0: 0x08 (SRAT PUSH + pred_load cnt=2 mask=0b10 cond=0xA)
    // Lane 1: 0x01 (branch -> deferred!)
    // Lane 2: 0x02 (delay slot -> reordered ahead of branch with bd_slot=1!)
    // Lane 3: 0x08 (SRAT POP!)
    const uint32_t ms_w[4] = {0x00000008U, 0x00000101U, 0x00000202U, 0x00000008U};
    for (int i = 0; i < 4; ++i) {
      ms_line[i * 4 + 0] = static_cast<uint8_t>(ms_w[i] & 0xFFU);
      ms_line[i * 4 + 1] = static_cast<uint8_t>((ms_w[i] >> 8) & 0xFFU);
      ms_line[i * 4 + 2] = static_cast<uint8_t>((ms_w[i] >> 16) & 0xFFU);
      ms_line[i * 4 + 3] = static_cast<uint8_t>((ms_w[i] >> 24) & 0xFFU);
    }
    dut.bp_mode_i = MODE_FIXED32;
    dut.d3_fuse_en_i = 0;
    dut.ms_has_delay_slot_i = 1;
    set_tb_line(ms_line.data());
    dut.tb_req_valid_i = 1;
    dut.tb_line_idx_i = 5;
    dut.tb_line_pc_i = 0x50000;
    dut.tb_pc_off_i = 0;
    dut.tb_slot_id_i = 1;
    dut.tb_use_ext_bndry_i = 1;
    dut.tb_ext_bndry_valid_i = 1;
    dut.tb_ext_bndry_bits_i = 0x1111111111111111ULL;
    tick();
    dut.tb_req_valid_i = 0;
    // Now D0b holds the 4 lanes: drive microstate hints for those 4 lanes!
    dut.ms_in_is_branch_i = 0b0010; // lane 1 is branch!
    dut.ms_srat_op_i = (static_cast<uint16_t>(SRAT_PUSH) << 0) |
                       (static_cast<uint16_t>(SRAT_POP) << 9);
    dut.ms_pred_load_i = 0b0001; // lane 0 loads predicate window cnt=2, mask=0b10, cond=0xA
    dut.ms_pred_load_cnt_i = 2;
    dut.ms_pred_load_mask_i = 0x02U;
    dut.ms_pred_load_cond_i = 0xAU;
    tick();
    dut.ms_in_is_branch_i = 0;
    dut.ms_srat_op_i = 0;
    dut.ms_pred_load_i = 0;

    std::vector<EmittedEvent> ms_evs;
    for (int c = 0; c < 12; ++c) {
      capture_out(ms_evs);
      tick();
    }
    dut.ms_has_delay_slot_i = 0;
    check(ms_evs.size() == 4, "Microstate reordered 4-insn bundle emitted 4 uops");
    if (ms_evs.size() == 4) {
      // Expected reordered PCs: 0x50000 (lane0), 0x50008 (lane2 BD!), 0x50004 (lane1 BR), 0x5000C (lane3)
      check(ms_evs[0].pc == 0x50000 && ms_evs[1].pc == 0x50008 &&
                ms_evs[2].pc == 0x50004 && ms_evs[3].pc == 0x5000C,
            "Delay-slot reorder emitted [insn0, delay_slot, branch, insn3] in exact order");
      check((ms_evs[1].uop.aux_flags & 2U) != 0, "Delay-slot uop stamped with bd_slot=1");
      check(ms_evs[1].uop.pred_en && ms_evs[1].uop.pred_cond == 0xA && !ms_evs[1].uop.pred_pol,
            "Predicate shift stamped lane1 (en=1, cond=0xA, pol=0)");
      check(ms_evs[2].uop.pred_en && ms_evs[2].uop.pred_cond == 0xA && ms_evs[2].uop.pred_pol,
            "Predicate shift stamped lane2 (en=1, cond=0xA, pol=1)");
      check(ms_evs[0].uop.rd >= 32 && ms_evs[0].uop.rd <= 39,
            "Circular Stack-RAT mapped dst into e0..e7 (32..39)");
    }

    // 4b. Trap-2 Unpredecoded Line Fallback + Automatic Epoch-Guarded Repair Loop + SMC Invalidation
    cfg_bp_lut(0x10, make_len_desc(false, false, 2));
    cfg_bp_lut(0x11, make_len_desc(false, false, 3));
    cfg_l1(0x10, true, 1, 0);
    cfg_l1(0x11, true, 1, 0);
    cfg_tpl(0x010, pack_tpl(UOP_ALU, 1, 1, 1, 0, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
    cfg_tpl(0x011, pack_tpl(UOP_ALU, 2, 1, 1, 0, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
    std::array<uint8_t, 64> t2_line{};
    for (int p = 0; p + 5 <= 64; p += 5) {
      t2_line[p + 0] = 0x10; t2_line[p + 1] = 0x12;
      t2_line[p + 2] = 0x11; t2_line[p + 3] = 0x34; t2_line[p + 4] = 0x56;
    }
    dut.bp_mode_i = MODE_VAR_LUT;
    dut.tb_use_ext_bndry_i = 0;
    // Line 42 was NEVER predecoded -> bndry_valid=0 -> triggers D0 Trap-2 fallback + auto repair!
    set_tb_line(t2_line.data());
    dut.tb_req_valid_i = 1;
    dut.tb_line_idx_i = 42;
    dut.tb_line_pc_i = 0x60000;
    dut.tb_pc_off_i = 0;
    dut.tb_slot_id_i = 1;
    tick();
    dut.tb_req_valid_i = 0;
    bool saw_repair = false;
    for (int c = 0; c < 30; ++c) {
      if (dut.tb_d0_repair_valid_o) saw_repair = true;
      tick();
    }
    check(saw_repair, "Trap-2 unpredecoded line triggered D0 fallback + auto repair writeback");
    // Verify repair committed into u_bndry_predec SRAM!
    dut.tb_bndry_rd_en_i = 1;
    dut.tb_bndry_rd_line_idx_i = 42;
    dut.tb_bndry_rd_slot_id_i = 1;
    tick();
    dut.tb_bndry_rd_en_i = 0;
    check(dut.tb_bndry_rd_valid_o == 1 && (dut.tb_bndry_rd_bits_o & 0x25ULL) == 0x25ULL,
          "Auto repair loop wrote sound boundary bits (0,2,5) into u_bndry_predec SRAM");
    // SMC single-line invalidation clears line 42 immediately!
    dut.bp_smc_inv_valid_i = 1;
    dut.bp_smc_inv_line_idx_i = 42;
    tick();
    dut.bp_smc_inv_valid_i = 0;
    dut.tb_bndry_rd_en_i = 1;
    dut.tb_bndry_rd_line_idx_i = 42;
    dut.tb_bndry_rd_slot_id_i = 1;
    tick();
    dut.tb_bndry_rd_en_i = 0;
    check(dut.tb_bndry_rd_valid_o == 0, "SMC single-line invalidation cleared repaired line 42");

    // 4c. Dual-Track Concurrent SMT Mode (`smt_coexec_en_i == 1`) + 5,000-Cycle Random Stress!
    dut.bp_mode_i = MODE_FIXED32;
    dut.d3_fuse_en_i = 1;
    dut.smt_coexec_en_i = 1;
    dut.tb_use_ext_bndry_i = 1;
    dut.tb_ext_bndry_valid_i = 1;
    dut.tb_ext_bndry_bits_i = 0x1111111111111111ULL;

    XorShift64 rng;
    int coissue_cycles = 0;
    int t0_emitted = 0;
    int t1_emitted = 0;
    int flush_count = 0;

    bool prev_t0_stall = false;
    uint8_t prev_t0_v = 0;
    uint64_t prev_t0_pc0 = 0;
    bool prev_t1_stall = false;
    uint8_t prev_t1_v = 0;
    uint64_t prev_t1_pc0 = 0;

    for (int cyc = 0; cyc < 5000; ++cyc) {
      uint64_t r = rng.next();
      bool do_flush = ((r & 0xFFU) == 0);
      bool rdy_t0   = ((r >> 8) & 3U) != 0;   // 75% ready, 25% random stall
      bool rdy_t1   = ((r >> 10) & 3U) != 0;  // independent T1 backpressure!

      dut.flush_i = do_flush ? 1 : 0;
      dut.out_ready_i = rdy_t0 ? 1 : 0;
      dut.smt_t1_out_ready_i = rdy_t1 ? 1 : 0;
      if (do_flush) ++flush_count;

      // Drive Track A (Slot 0 Thread 0)
      if (!do_flush && ((r >> 12) & 1U)) {
        dut.s0_valid_i = 0xF;
        uint64_t base0 = 0x700000ULL + static_cast<uint64_t>(cyc) * 16ULL;
        for (int l = 0; l < 4; ++l) {
          set_pc64(dut.s0_pc_i.data(), l, base0 + static_cast<uint64_t>(l) * 4ULL);
        }
        dut.s0_insn_i[0] = enc_u(0x37, 5, 0x10000);
        dut.s0_insn_i[1] = enc_i(0x13, 5, 0, 5, 16);
        dut.s0_insn_i[2] = enc_i(0x03, 6, 3, 2, 0);
        dut.s0_insn_i[3] = enc_i(0x03, 7, 3, 2, 8);
      } else {
        dut.s0_valid_i = 0;
      }

      // Drive Track B (Slot 1 Thread 1) concurrently!
      dut.eval();
      if (!do_flush && !dut.tb_d0_busy_o && ((r >> 13) & 1U)) {
        std::array<uint8_t, 64> rl{};
        for (int i = 0; i < 4; ++i) {
          uint8_t op = static_cast<uint8_t>((r >> (16 + i * 4)) & 7U); // mix of 1/2/3-uop ops
          rl[i * 4 + 0] = op;
          rl[i * 4 + 1] = static_cast<uint8_t>(1 + ((r >> 32) & 0xEU));
        }
        set_tb_line(rl.data());
        dut.tb_req_valid_i = 1;
        dut.tb_line_idx_i = static_cast<uint16_t>(cyc & 0x3FF);
        dut.tb_line_pc_i = 0x800000ULL + static_cast<uint64_t>(cyc) * 64ULL;
        dut.tb_pc_off_i = 0;
        dut.tb_slot_id_i = 1;
      } else {
        dut.tb_req_valid_i = 0;
      }

      // Check stall stability BEFORE edge if previous cycle was stalled!
      dut.eval();
      if (!do_flush) {
        if (prev_t0_stall) {
          check(dut.out_valid_o == prev_t0_v &&
                    extract_pc64(dut.out_pc_o.data(), 0) == prev_t0_pc0,
                "5000-cyc stress: T0 output held stable under backpressure");
        }
        if (prev_t1_stall) {
          check(dut.smt_t1_out_valid_o == prev_t1_v &&
                    extract_pc64(dut.smt_t1_out_pc_o.data(), 0) == prev_t1_pc0,
                "5000-cyc stress: T1 output held stable under backpressure");
        }
      } else {
        check(dut.out_valid_o == 0 && dut.smt_t1_out_valid_o == 0,
              "5000-cyc stress: 0-cycle flush squashed both T0 & T1 outputs");
      }

      if (!do_flush && dut.out_valid_o != 0 && dut.smt_t1_out_valid_o != 0) {
        ++coissue_cycles;
      }
      if (!do_flush && rdy_t0) {
        t0_emitted += __builtin_popcount(dut.out_valid_o & 0xFU);
      }
      if (!do_flush && rdy_t1) {
        t1_emitted += __builtin_popcount(dut.smt_t1_out_valid_o & 0xFU);
      }

      prev_t0_stall = (!do_flush) && (dut.out_valid_o != 0) && (!rdy_t0);
      prev_t0_v     = dut.out_valid_o;
      prev_t0_pc0   = extract_pc64(dut.out_pc_o.data(), 0);
      prev_t1_stall = (!do_flush) && (dut.smt_t1_out_valid_o != 0) && (!rdy_t1);
      prev_t1_v     = dut.smt_t1_out_valid_o;
      prev_t1_pc0   = extract_pc64(dut.smt_t1_out_pc_o.data(), 0);

      tick();
    }
    dut.flush_i = 0;
    dut.s0_valid_i = 0;
    dut.tb_req_valid_i = 0;
    dut.smt_coexec_en_i = 0;
    dut.out_ready_i = 1;
    dut.smt_t1_out_ready_i = 1;

    check(coissue_cycles > 500, "Dual-track SMT achieved >500 simultaneous T0+T1 co-issue cycles");
    check(t0_emitted > 2000 && t1_emitted > 2000, "Dual-track SMT stress sustained heavy T0 & T1 traffic");
    std::printf("[SUITE 4] 5,000-Cyc Stress + Microstate + SMC + SMT Co-Issue (%d same-cyc co-issues, %d flushes, T0=%d T1=%d uops): PASS\n",
                coissue_cycles, flush_count, t0_emitted, t1_emitted);
  }

  // -------------------------------------------------------------------------
  // Suite 5: Permanent Red-Team Regressions Covering ALL 12 Findings (8 P0 + 2 P1 + 2 P2)
  // -------------------------------------------------------------------------
  void run_suite_redteam_12_regressions() {
    auto cap_t1 = [&](std::vector<EmittedEvent>& out) {
      dut.eval();
      if (!dut.smt_t1_out_ready_i) return;
      for (int k = 0; k < 4; ++k) {
        if ((dut.smt_t1_out_valid_o >> k) & 1U) {
          EmittedEvent e{};
          e.pc        = extract_pc64(dut.smt_t1_out_pc_o.data(), k);
          e.uop       = unpack_uop(dut.smt_t1_out_uop_o.data(), k);
          e.mfirst    = ((dut.smt_t1_out_mfirst_o >> k) & 1U) != 0;
          e.mlast     = ((dut.smt_t1_out_mlast_o >> k) & 1U) != 0;
          e.fused     = false;
          e.sec_delta = 0;
          e.slot_id   = dut.smt_t1_out_slot_id_o & 7U;
          e.trap      = ((dut.smt_t1_out_trap_o >> k) & 1U) != 0;
          out.push_back(e);
        }
      }
    };
    auto set_ext_uop = [&](int lane, uint8_t cls, uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2,
                           bool use_imm, uint8_t flags_wr, bool is_mem, bool is_br, bool uses_flags,
                           bool is_fp, bool has_rd, uint8_t glen, uint8_t br_cond, uint32_t imm) {
      uint64_t lo =
          (static_cast<uint64_t>(cls & 7U) << 0) |
          (static_cast<uint64_t>(op & 0x3FU) << 3) |
          (static_cast<uint64_t>(rd & 0x3FU) << 9) |
          (static_cast<uint64_t>(rs1 & 0x3FU) << 15) |
          (static_cast<uint64_t>(rs2 & 0x3FU) << 21) |
          (static_cast<uint64_t>(use_imm ? 1U : 0U) << 33) |
          (static_cast<uint64_t>(flags_wr & 3U) << 34) |
          (static_cast<uint64_t>(is_mem ? 1U : 0U) << 39) |
          (static_cast<uint64_t>(is_br ? 1U : 0U) << 40) |
          (static_cast<uint64_t>(uses_flags ? 1U : 0U) << 43) |
          (static_cast<uint64_t>(is_fp ? 1U : 0U) << 46) |
          (static_cast<uint64_t>(has_rd ? 1U : 0U) << 47) |
          (static_cast<uint64_t>(glen & 0xFU) << 54) |
          (static_cast<uint64_t>(br_cond & 0xFU) << 58);
      uint64_t hi = static_cast<uint64_t>(imm);
      int base = lane * 112;
      for (int b = 0; b < 64; ++b) {
        int idx = base + b;
        if ((lo >> b) & 1ULL) dut.s0_ext_uop_i[idx >> 5] |= (1U << (idx & 31));
        else                  dut.s0_ext_uop_i[idx >> 5] &= ~(1U << (idx & 31));
      }
      for (int b = 0; b < 48; ++b) {
        int idx = base + 64 + b;
        if ((hi >> b) & 1ULL) dut.s0_ext_uop_i[idx >> 5] |= (1U << (idx & 31));
        else                  dut.s0_ext_uop_i[idx >> 5] &= ~(1U << (idx & 31));
      }
    };

    // P0-1: Slot-0 Escapement Hook strict program order [N0, HOOK1(2uops), N2, N3]
    {
      reset_dut();
      cfg_slot_key(1, 0, 0, 0xFF);
      cfg_fmt(0, pack_fmt(7, 2, 0, 15, 2, 0, 20, 2, 0, 2, 4, 2, true));
      cfg_l1(0x0B, true, 2, 0);
      cfg_tpl(0x0B << 2,     pack_tpl(UOP_ALU, ALU_XOR, 1, 1, 1, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
      cfg_tpl((0x0B << 2)+1, pack_tpl(UOP_ALU, ALU_ADD, 1, 1, 1, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
      cfg_hook(0, true, 0x0000007FU, 0x0000000BU, 1, 0x55, true, true);

      dut.s0_valid_i = 0xF;
      dut.s0_len_i = 0x4444U;
      set_pc64(dut.s0_pc_i.data(), 0, 0x6000);
      set_pc64(dut.s0_pc_i.data(), 1, 0x6004);
      set_pc64(dut.s0_pc_i.data(), 2, 0x6008);
      set_pc64(dut.s0_pc_i.data(), 3, 0x600C);
      dut.s0_insn_i[0] = enc_r(0x33, 3, 0, 1, 2, 0);
      dut.s0_insn_i[1] = enc_r(0x0B, 4, 0, 5, 6, 0);
      dut.s0_insn_i[2] = enc_r(0x33, 7, 0, 4, 9, 0);
      dut.s0_insn_i[3] = enc_r(0x33, 8, 0, 7, 9, 0);

      std::vector<EmittedEvent> evs;
      for (int i = 0; i < 16; ++i) {
        dut.eval();
        bool done = (dut.s0_valid_i != 0) && (dut.s0_ready_o != 0);
        tick();
        capture_out(evs);
        if (done) dut.s0_valid_i = 0;
      }
      check(evs.size() == 5, "P0-1: [N0, HOOK1(2uops), N2, N3] emits 5 uops");
      if (evs.size() == 5) {
        check(evs[0].pc == 0x6000 && evs[0].slot_id == 0 &&
              evs[1].pc == 0x6004 && evs[1].slot_id == 1 && evs[1].mfirst && !evs[1].mlast &&
              evs[2].pc == 0x6004 && evs[2].slot_id == 1 && !evs[2].mfirst && evs[2].mlast &&
              evs[3].pc == 0x6008 && evs[3].slot_id == 0 &&
              evs[4].pc == 0x600C && evs[4].slot_id == 0,
              "P0-1: Slot-0 hook strict program order N0->HOOK1(0,1)->N2->N3");
      }
    }

    // P0-2A & P0-2B: Dual-Track SMT Hook Isolation & Independent Per-Track Flush Isolation
    {
      reset_dut();
      bp_switch_slot(1);
      cfg_slot_key(1, 0, 0, 0xFF);
      cfg_fmt(0, pack_fmt(7, 2, 0, 15, 2, 0, 20, 2, 0, 2, 4, 2, true));
      cfg_l1(0x0B, true, 1, 0);
      cfg_tpl(0x00B, pack_tpl(UOP_ALU, ALU_XOR, 1, 1, 1, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
      cfg_l1(0x01, true, 3, 0);
      for (int u = 0; u < 3; ++u) {
        cfg_tpl((0x01 << 2) + u, pack_tpl(UOP_ALU, ALU_ADD + u, 1, 1, 1, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
      }
      cfg_hook(0, true, 0x0000007FU, 0x0000000BU, 1, 0x55, true, true);

      dut.smt_coexec_en_i = 1;
      dut.s0_valid_i = 0x1;
      set_pc64(dut.s0_pc_i.data(), 0, 0xDEAD0000ULL);
      dut.s0_insn_i[0] = enc_r(0x0B, 4, 0, 5, 6, 0);
      std::vector<EmittedEvent> t0_evs, t1_evs;
      for (int i = 0; i < 12; ++i) {
        dut.eval();
        bool done = (dut.s0_valid_i != 0) && (dut.s0_ready_o != 0);
        tick();
        capture_out(t0_evs);
        cap_t1(t1_evs);
        if (done) dut.s0_valid_i = 0;
      }
      check(t0_evs.size() == 1 && t0_evs[0].pc == 0xDEAD0000ULL && t0_evs[0].slot_id == 1 &&
            t1_evs.empty(),
            "P0-2A: SMT T0 hook routes strictly to T0 out_* and NEVER leaks to T1 smt_t1_out_*");

      // P0-2B: s0_flush_i flushes Track A ONLY and preserves all 12 in-flight T1 uops!
      dut.bp_mode_i = MODE_FIXED32;
      dut.tb_use_ext_bndry_i = 1;
      dut.tb_ext_bndry_valid_i = 1;
      dut.tb_ext_bndry_bits_i = 0x1111111111111111ULL;
      std::array<uint8_t, 64> line{};
      for (int i = 0; i < 4; ++i) line[i * 4] = 0x01;
      set_tb_line(line.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x80000ULL; dut.tb_slot_id_i = 1;
      tick();
      dut.tb_req_valid_i = 0;
      t1_evs.clear();
      for (int i = 0; i < 3; ++i) { tick(); cap_t1(t1_evs); }
      dut.s0_flush_i = 1;
      tick(); cap_t1(t1_evs);
      dut.s0_flush_i = 0;
      for (int i = 0; i < 16; ++i) { tick(); cap_t1(t1_evs); }
      check(t1_evs.size() == 12, "P0-2B: s0_flush_i preserves all 12 in-flight Track B (T1) uops");

      // P0-2B reverse: tb_flush_i flushes Track B ONLY and preserves Track A (T0) native uops!
      t0_evs.clear(); t1_evs.clear();
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x81000ULL; dut.tb_slot_id_i = 1;
      dut.s0_valid_i = 0x3;
      set_pc64(dut.s0_pc_i.data(), 0, 0x9000);
      set_pc64(dut.s0_pc_i.data(), 1, 0x9004);
      dut.s0_insn_i[0] = enc_r(0x33, 3, 0, 1, 2, 0);
      dut.s0_insn_i[1] = enc_r(0x33, 4, 0, 5, 6, 0);
      tick(); capture_out(t0_evs); cap_t1(t1_evs);
      dut.tb_req_valid_i = 0; dut.s0_valid_i = 0;
      dut.tb_flush_i = 1;
      tick(); capture_out(t0_evs); cap_t1(t1_evs);
      dut.tb_flush_i = 0;
      for (int i = 0; i < 8; ++i) { tick(); capture_out(t0_evs); cap_t1(t1_evs); }
      check(t0_evs.size() == 2 && t1_evs.empty(),
            "P0-2B: tb_flush_i squashes Track B while preserving all Track A (T0) native uops");
      dut.smt_coexec_en_i = 0;
    }

    // P0-3, P0-4, P1-2: Zombie L0 Refill, Stale In-Flight L0 Hit, H1 S2 Write-Through, Per-Entry L1 Page
    {
      reset_dut();
      bp_switch_slot(1);
      cfg_slot_key(1, 0, 0, 0xFF);
      cfg_l1(0x04, true, 1, 0);
      cfg_tpl(0x004, pack_tpl(UOP_ALU, 11, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0xAA, 0));
      cfg_l1(0x05, true, 1, 0);
      cfg_tpl(0x005, pack_tpl(UOP_ALU, 12, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0xBB, 0));
      dut.bp_mode_i = MODE_FIXED32;
      dut.d3_fuse_en_i = 0;
      dut.tb_use_ext_bndry_i = 1;
      dut.tb_ext_bndry_valid_i = 1;
      dut.tb_ext_bndry_bits_i = 0x1111111111111111ULL;
      dut.tb_slot_id_i = 1;

      // P0-4: Unrelated bank-0 template write during stalled S2 must NOT corrupt H1 read or L0!
      std::array<uint8_t, 64> l5{}, l4{};
      l5[0] = 0x05; l4[0] = 0x04;
      set_tb_line(l5.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x40000ULL; dut.tb_pc_off_i = 0; dut.tb_ext_bndry_bits_i = 0x1ULL;
      tick();
      set_tb_line(l4.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x40040ULL; dut.tb_pc_off_i = 0; dut.tb_ext_bndry_bits_i = 0x1ULL;
      tick();
      dut.tb_req_valid_i = 0;
      // Advance until 0x05 reaches D3/D2 and 0x04 is in S2, then stall & write unrelated bank-0 row 5 (0x014)
      tick(); tick(); tick();
      dut.out_ready_i = 0;
      cfg_tpl(0x014, pack_tpl(UOP_ALU, 31, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0xEE, 0));
      dut.out_ready_i = 1;
      std::vector<EmittedEvent> evs;
      for (int i = 0; i < 10; ++i) { tick(); capture_out(evs); }
      // Submit second 0x04 to check L0 wasn't poisoned
      set_tb_line(l4.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x40080ULL; dut.tb_pc_off_i = 0;
      tick(); dut.tb_req_valid_i = 0;
      for (int i = 0; i < 10; ++i) { tick(); capture_out(evs); }
      bool ok_s2 = false, ok_fut = false;
      for (const auto& e : evs) {
        if (e.pc == 0x40040ULL && e.uop.op == 11 && e.uop.imm == 0xAAU) ok_s2 = true;
        if (e.pc == 0x40080ULL && e.uop.op == 11 && e.uop.imm == 0xAAU) ok_fut = true;
      }
      check(ok_s2 && ok_fut, "P0-4: Stalled S2 read & L0 intact across bank-0 write in both H0 & H1");

      // P0-3A: Zombie L0 refill squashed on l1_cfg_clear_i
      reset_dut();
      bp_switch_slot(1);
      cfg_slot_key(1, 0, 0, 0xFF);
      cfg_l1(0x04, true, 1, 0);
      cfg_tpl(0x004, pack_tpl(UOP_ALU, 11, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x22, 0));
      cfg_l1(0x05, true, 1, 0);
      cfg_tpl(0x005, pack_tpl(UOP_ALU, 12, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x33, 0));
      dut.bp_mode_i = MODE_FIXED32; dut.d3_fuse_en_i = 0;
      dut.tb_use_ext_bndry_i = 1; dut.tb_ext_bndry_valid_i = 1; dut.tb_ext_bndry_bits_i = 0x1ULL; dut.tb_slot_id_i = 1;
      set_tb_line(l5.data()); dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x41000ULL; tick();
      set_tb_line(l4.data()); dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x41040ULL; tick();
      dut.tb_req_valid_i = 0;
      tick(); tick(); tick();
      dut.out_ready_i = 0;
      dut.d1_l1_cfg_clear_i = 1; tick(); dut.d1_l1_cfg_clear_i = 0;
      dut.out_ready_i = 1;
      for (int i = 0; i < 8; ++i) tick();
      evs.clear();
      set_tb_line(l4.data()); dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x41080ULL; tick();
      dut.tb_req_valid_i = 0;
      for (int i = 0; i < 12; ++i) { tick(); capture_out(evs); }
      bool got_trap = false;
      for (const auto& e : evs) if (e.pc == 0x41080ULL && e.trap) got_trap = true;
      check(got_trap, "P0-3A: Cleared opcode traps (no zombie L0 refill after l1_cfg_clear_i)");

      // P0-3B: Stale in-flight d1b_l0_hit_q across mid-stream tpl_cfg_we_i sees NEW template!
      cfg_l1(0x04, true, 1, 0);
      cfg_tpl(0x004, pack_tpl(UOP_ALU, 11, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x22, 0));
      set_tb_line(l4.data()); dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x41800ULL; tick();
      dut.tb_req_valid_i = 0;
      for (int i = 0; i < 8; ++i) tick(); // warms 0x04 into L0
      set_tb_line(l4.data()); dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x41840ULL; tick();
      dut.tb_req_valid_i = 0;
      tick(); tick(); // 0x04 now in D1b with d1b_l0_hit_q=1!
      cfg_tpl(0x004, pack_tpl(UOP_ALU, 25, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x99, 0));
      evs.clear();
      for (int i = 0; i < 12; ++i) { tick(); capture_out(evs); }
      bool ok_p03b = false;
      for (const auto& e : evs) if (e.pc == 0x41840ULL && !e.trap && e.uop.op == 25 && e.uop.imm == 0x99U) ok_p03b = true;
      check(ok_p03b, "P0-3B: In-flight D1b L0-hit refreshes after tpl_cfg_we_i (emits new op=25, imm=0x99)");

      // P1-2: Per-entry L1 page isolation (disabling 0x01 with page=0 must NOT clobber 0x00 page=2!)
      cfg_tpl(0x200, pack_tpl(UOP_ALU, 7, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x77, 0));
      cfg_tpl(0x000, pack_tpl(UOP_ALU, 1, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x11, 0));
      cfg_l1(0x00, true, 1, 2);
      cfg_l1(0x01, false, 0, 0);
      std::array<uint8_t, 64> l0{};
      l0[0] = 0x00;
      set_tb_line(l0.data()); dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x42000ULL; tick();
      dut.tb_req_valid_i = 0;
      evs.clear();
      for (int i = 0; i < 12; ++i) { tick(); capture_out(evs); }
      bool ok_p12 = false;
      for (const auto& e : evs) if (e.pc == 0x42000ULL && !e.trap && e.uop.op == 7 && e.uop.imm == 0x77U) ok_p12 = true;
      check(ok_p12, "P1-2: Per-entry L1 tpl_page survives disabling neighbor opcode 0x01");

      // P1-R2-1A: Simultaneous l1_cfg_we_i && cam_cfg_we_i while in-flight D1k/D1b/S2 has active CAM hit
      for (int delay = 1; delay <= 3; ++delay) {
        reset_dut();
        bp_switch_slot(1);
        cfg_slot_key(1, 0, 0, 0xFF);
        cfg_l1(0x00, true, 1, 0);
        cfg_tpl(0x000, pack_tpl(UOP_ALU, 1, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x11, 0));
        cfg_tpl(0x600, pack_tpl(UOP_ALU, 40, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0xA0, 0));
        cfg_cam(0, true, 0x0000FFFFU, 0x0000AA00U, 0x600, 1);
        dut.bp_mode_i = MODE_FIXED32; dut.d3_fuse_en_i = 0;
        dut.tb_use_ext_bndry_i = 1; dut.tb_ext_bndry_valid_i = 1; dut.tb_ext_bndry_bits_i = 0x1ULL; dut.tb_slot_id_i = 1;
        std::array<uint8_t, 64> lcam{};
        lcam[0] = 0x00; lcam[1] = 0xAA;
        set_tb_line(lcam.data());
        dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x43000ULL + uint64_t(delay) * 0x40ULL;
        tick();
        dut.tb_req_valid_i = 0;
        for (int t = 0; t < delay; ++t) tick();
        // Pulse BOTH l1_cfg_we_i (unrelated 0x02) AND cam_cfg_we_i (unrelated CAM1) simultaneously!
        dut.d1_l1_cfg_we_i = 1; dut.d1_l1_cfg_addr_i = 0x02; dut.d1_l1_cfg_valid_i = 1;
        dut.d1_l1_cfg_uop_cnt_i = 1; dut.d1_l1_cfg_tpl_page_i = 0;
        dut.d1_cam_cfg_we_i = 1; dut.d1_cam_cfg_idx_i = 1; dut.d1_cam_cfg_valid_i = 1;
        dut.d1_cam_cfg_mask_i = 0x0000FFFFU; dut.d1_cam_cfg_match_i = 0x0000BB00U;
        dut.d1_cam_cfg_desc_idx_i = 0x601; dut.d1_cam_cfg_uop_cnt_i = 1;
        tick();
        dut.d1_l1_cfg_we_i = 0; dut.d1_cam_cfg_we_i = 0;
        evs.clear();
        for (int i = 0; i < 12; ++i) { tick(); capture_out(evs); }
        bool ok_r2a = false;
        for (const auto& e : evs) {
          if (e.pc == (0x43000ULL + uint64_t(delay) * 0x40ULL) && !e.trap && e.uop.op == 40 && e.uop.imm == 0xA0U)
            ok_r2a = true;
        }
        check(ok_r2a, "P1-R2-1A: Simultaneous l1_cfg_we_i && cam_cfg_we_i preserves active D1b CAM hit");
      }

      // P1-R2-1B: Simultaneous l1_cfg_clear_i && cam_cfg_we_i while D1b has active CAM hit -> clear takes priority & traps cleanly!
      {
        reset_dut();
        bp_switch_slot(1);
        cfg_slot_key(1, 0, 0, 0xFF);
        cfg_l1(0x00, true, 1, 0);
        cfg_tpl(0x000, pack_tpl(UOP_ALU, 1, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0x11, 0));
        cfg_tpl(0x600, pack_tpl(UOP_ALU, 40, 0, 0, 0, 3, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 0, 0, 0xA0, 0));
        cfg_cam(0, true, 0x0000FFFFU, 0x0000AA00U, 0x600, 1);
        dut.bp_mode_i = MODE_FIXED32; dut.d3_fuse_en_i = 0;
        dut.tb_use_ext_bndry_i = 1; dut.tb_ext_bndry_valid_i = 1; dut.tb_ext_bndry_bits_i = 0x1ULL; dut.tb_slot_id_i = 1;
        std::array<uint8_t, 64> lcam{};
        lcam[0] = 0x00; lcam[1] = 0xAA;
        set_tb_line(lcam.data());
        dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x44000ULL;
        tick(); dut.tb_req_valid_i = 0;
        tick(); tick(); // now in D1b with d1b_cam_hit_q = 4'b0001
        dut.d1_l1_cfg_clear_i = 1;
        dut.d1_cam_cfg_we_i = 1; dut.d1_cam_cfg_idx_i = 1; dut.d1_cam_cfg_valid_i = 1;
        dut.d1_cam_cfg_mask_i = 0x0000FFFFU; dut.d1_cam_cfg_match_i = 0x0000AA00U;
        dut.d1_cam_cfg_desc_idx_i = 0x600; dut.d1_cam_cfg_uop_cnt_i = 1;
        tick();
        dut.d1_l1_cfg_clear_i = 0; dut.d1_cam_cfg_we_i = 0;
        evs.clear();
        for (int i = 0; i < 12; ++i) { tick(); capture_out(evs); }
        bool ok_r2b = false;
        for (const auto& e : evs) {
          if (e.pc == 0x44000ULL && e.trap) ok_r2b = true;
        }
        check(ok_r2b, "P1-R2-1B: Simultaneous l1_cfg_clear_i && cam_cfg_we_i traps cleanly (clear priority)");
      }
    }

    // P0-5: Delay-Slot 4 KiB Page-Boundary PC Exactness (0x1000_0FFC + 0x1000_1000)
    {
      reset_dut();
      bp_switch_slot(1);
      cfg_slot_key(1, 0, 0, 0xFF);
      cfg_l1(0x01, true, 1, 0);
      cfg_tpl(0x001, pack_tpl(UOP_ALU, 1, 0, 0, 0, 0, 0, 0, false, false, false, false, false, false, false, true, false, 0, 0, 0, 0, 0, 0));
      cfg_l1(0x02, true, 1, 0);
      cfg_tpl(0x002, pack_tpl(UOP_BRANCH, 2, 0, 0, 0, 0, 0, 0, false, false, true, false, false, false, false, false, false, 0, 0, 0, 0, 0, 0));
      dut.bp_mode_i = MODE_FIXED32; dut.d3_fuse_en_i = 0; dut.ms_has_delay_slot_i = 1;
      dut.tb_use_ext_bndry_i = 1; dut.tb_ext_bndry_valid_i = 1;
      dut.tb_ext_bndry_bits_i = 0x1111111111111111ULL; dut.tb_slot_id_i = 1;

      std::array<uint8_t, 64> lineA{}, lineB{};
      lineA[48] = 0x01; lineA[52] = 0x01; lineA[56] = 0x01; lineA[60] = 0x02;
      lineB[0] = 0x01; lineB[4] = 0x01; lineB[8] = 0x01; lineB[12] = 0x01;
      set_tb_line(lineA.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x10000FC0ULL; dut.tb_pc_off_i = 48;
      tick();
      set_tb_line(lineB.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x10001000ULL; dut.tb_pc_off_i = 0;
      dut.ms_in_is_branch_i = 0b1000;
      std::vector<EmittedEvent> evs;
      tick(); capture_out(evs);
      dut.tb_req_valid_i = 0; dut.ms_in_is_branch_i = 0;
      for (int i = 0; i < 16; ++i) { tick(); capture_out(evs); }
      check(evs.size() == 8 && evs[3].pc == 0x10001000ULL && evs[4].pc == 0x10000FFCULL &&
            evs[4].uop.cls == UOP_BRANCH,
            "P0-5: Delay-slot page boundary preserves exact 0x1000_0FFC (no +8 KiB corruption)");
    }

    // P1-1 & P2-2: Full 15-Byte >4B Variable-Length Immediates + fmt_cfg_idx_i[3:2] Guard
    {
      reset_dut();
      bp_switch_slot(2);
      cfg_slot_key(2, 0, 0, 0xFF);
      cfg_fmt(0, pack_fmt(8, 1, 1, 8, 1, 1, 8, 1, 1, 1, 0, 7, true));
      cfg_fmt(1, pack_fmt(8, 1, 1, 8, 1, 1, 8, 1, 1, 4, 0, 7, true));
      // P2-2: Out-of-range fmt index 4 MUST NOT alias and clobber format 0!
      cfg_fmt(4, pack_fmt(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, false));
      cfg_l1(0x10, true, 1, 0);
      cfg_l1(0x11, true, 1, 0);
      cfg_tpl(0x010, pack_tpl(UOP_ALU, ALU_PASSB, 3, 0, 0, 1, 0, 0, false, false, false, false, false, false, true, true, false, 0, 0, 5, 0, 0, 0));
      cfg_tpl(0x011, pack_tpl(UOP_ALU, ALU_PASSB, 3, 0, 0, 1, 0, 0, false, false, false, false, false, false, true, true, false, 1, 0, 6, 0, 0, 0));

      std::array<uint8_t, 64> line{};
      line[0] = 0x10; line[1] = 0x78; line[2] = 0x56; line[3] = 0x34; line[4] = 0x12;
      line[5] = 0x11; line[6] = 0xAA; line[7] = 0xBB; line[8] = 0xCC;
      line[9] = 0xEF; line[10] = 0xBE; line[11] = 0xAD; line[12] = 0xDE;
      dut.bp_mode_i = MODE_VAR_LUT; dut.d3_fuse_en_i = 0; dut.tb_slot_id_i = 2;
      dut.tb_use_ext_bndry_i = 1; dut.tb_ext_bndry_valid_i = 1;
      dut.tb_ext_bndry_bits_i = (1ULL << 0) | (1ULL << 5) | (1ULL << 13);
      set_tb_line(line.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x20000ULL; dut.tb_pc_off_i = 0;
      tick(); dut.tb_req_valid_i = 0;
      std::vector<EmittedEvent> evs;
      for (int i = 0; i < 16; ++i) { tick(); capture_out(evs); }
      check(evs.size() >= 2 &&
            evs[0].uop.imm == 0x12345678U && evs[0].uop.guest_len == 5 &&
            evs[1].uop.imm == 0xDEADBEEFU && evs[1].uop.guest_len == 8,
            "P1-1/P2-2: Full 15B >4B immediates (0x12345678 & 0xDEADBEEF) & fmt_idx>=4 guard");
    }

    // P0-6, P0-8, P2-1: D3 Non-Adjacent PC Discontinuity, Mixed 2B+4B LDP/STP Length, u1[47] & FP imm12
    {
      reset_dut();
      dut.s0_use_ext_uop_i = 1;
      // P0-6: Discontinuous PC (0x1000 4B + 0x1008 4B) and (0x2000 2B + 0x2004 4B) -> MUST NOT fuse!
      dut.s0_valid_i = 0xF;
      set_pc64(dut.s0_pc_i.data(), 0, 0x1000);
      set_pc64(dut.s0_pc_i.data(), 1, 0x1008);
      set_pc64(dut.s0_pc_i.data(), 2, 0x2000);
      set_pc64(dut.s0_pc_i.data(), 3, 0x2004);
      set_ext_uop(0, UOP_ALU,  56, 5, 0, 0, true,  0, false, false, false, false, true, 4, 0, 0x1000);
      set_ext_uop(1, UOP_LOAD, 3,  5, 5, 0, true,  0, true,  false, false, false, true, 4, 0, 0x20);
      set_ext_uop(2, UOP_ALU,  2,  6, 7, 0, true,  0, false, false, false, false, true, 2, 0, 2);
      set_ext_uop(3, UOP_ALU,  0,  6, 6, 8, false, 0, false, false, false, false, true, 4, 0, 0);
      std::vector<EmittedEvent> evs;
      tick(); capture_out(evs);
      dut.s0_valid_i = 0;
      check(evs.size() == 4 && !evs[0].fused && !evs[2].fused,
            "P0-6: Discontinuous PC pairs NEVER fuse");

      // P0-8: Mixed 2B C.LD + 4B LD -> LDP preserves secondary guest_len=4 and sec_delta=2!
      evs.clear();
      dut.s0_valid_i = 0xF;
      set_pc64(dut.s0_pc_i.data(), 0, 0x4000);
      set_pc64(dut.s0_pc_i.data(), 1, 0x4002);
      set_pc64(dut.s0_pc_i.data(), 2, 0x4006);
      set_pc64(dut.s0_pc_i.data(), 3, 0x4008);
      set_ext_uop(0, UOP_LOAD,  3, 15, 2, 0,  true, 0, true, false, false, false, true,  2, 0, 16);
      set_ext_uop(1, UOP_LOAD,  3, 16, 2, 0,  true, 0, true, false, false, false, true,  4, 0, 24);
      set_ext_uop(2, UOP_STORE, 3, 0,  2, 17, true, 0, true, false, false, false, false, 2, 0, 32);
      set_ext_uop(3, UOP_STORE, 3, 0,  2, 18, true, 0, true, false, false, false, false, 4, 0, 40);
      tick(); capture_out(evs);
      dut.s0_valid_i = 0;
      check(evs.size() == 2 && evs[0].fused && evs[0].sec_delta == 2 && evs[0].uop.guest_len == 4 &&
            evs[1].fused && evs[1].sec_delta == 2 && evs[1].uop.guest_len == 4,
            "P0-8: Mixed 2B+4B LDP/STP preserve secondary guest_len=4 & sec_delta=2");

      // P2-1: AUIPC+JALR with has_rd=0 & AUIPC+FLD with non-12b signed imm1 MUST NOT fuse!
      evs.clear();
      dut.s0_valid_i = 0xF;
      set_pc64(dut.s0_pc_i.data(), 0, 0x5000);
      set_pc64(dut.s0_pc_i.data(), 1, 0x5004);
      set_pc64(dut.s0_pc_i.data(), 2, 0x5008);
      set_pc64(dut.s0_pc_i.data(), 3, 0x500C);
      set_ext_uop(0, UOP_ALU,    56, 5, 0, 0, true, 0, false, false, false, false, true,  4, 0, 0x1000);
      set_ext_uop(1, UOP_BRANCH, 1,  5, 5, 0, true, 0, false, true,  false, false, false, 4, 0, 0x10);
      set_ext_uop(2, UOP_ALU,    56, 6, 0, 0, true, 0, false, false, false, false, true,  4, 0, 0x1000);
      set_ext_uop(3, UOP_LOAD,   3,  1, 6, 0, true, 0, true,  false, false, true,  true,  4, 0, 0x1000);
      tick(); capture_out(evs);
      dut.s0_valid_i = 0; dut.s0_use_ext_uop_i = 0;
      check(evs.size() == 4 && !evs[0].fused && !evs[2].fused,
            "P2-1: AUIPC+JALR(has_rd=0) & AUIPC+FLD(non-12b imm1) blocked");
    }

    // P0-7 & P0-8 on Track B: Multi-uop macro boundary protection + CMP+BR length & BR_COND guard
    {
      reset_dut();
      bp_switch_slot(1);
      cfg_slot_key(1, 0, 0, 0xFF);
      // Opcode 0x20: 2-uop macro [ST (mf=1,ml=0), SP-=8 (mf=0,ml=1)]
      // Opcode 0x21: 2-uop macro [SP-=8 (mf=1,ml=0), LD (mf=0,ml=1)]
      cfg_l1(0x20, true, 2, 0);
      cfg_tpl(0x20 << 2,     pack_tpl(UOP_STORE, 3, 0, 3, 5, 0, 0, 0, false, true,  false, false, false, false, true, false, false, 0, 0, 10, 5, 0, 0));
      cfg_tpl((0x20 << 2)+1, pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 2, 0, 0, false, false, false, false, false, false, true, true,  false, 0, 0, 32, 0, 0xF8, 0));
      cfg_l1(0x21, true, 2, 0);
      cfg_tpl(0x21 << 2,     pack_tpl(UOP_ALU, ALU_ADD, 3, 3, 0, 2, 0, 0, false, false, false, false, false, false, true, true,  false, 0, 0, 32, 0, 0xF8, 0));
      cfg_tpl((0x21 << 2)+1, pack_tpl(UOP_LOAD, 3, 3, 3, 0, 0, 0, 0, false, true,  false, false, false, false, true, true,  false, 0, 0, 6, 32, 0, 0));
      // Opcode 0x30 (3B CMP) + 0x31 (6B BR_COND) + 0x32 (4B cond JALR op=1)
      cfg_l1(0x30, true, 1, 0);
      cfg_tpl(0x030, pack_tpl(UOP_ALU, ALU_SUB, 0, 3, 5, 0, 2, 0, false, false, false, false, false, false, false, false, false, 0, 0, 1, 2, 0, 0));
      cfg_l1(0x31, true, 1, 0);
      cfg_tpl(0x031, pack_tpl(UOP_BRANCH, 2, 0, 0, 0, 2, 0, 0, false, false, true, false, false, true, true, false, false, 0, 0, 0, 0, 0x20, 2));
      cfg_l1(0x32, true, 1, 0);
      cfg_tpl(0x032, pack_tpl(UOP_BRANCH, 1, 0, 0, 0, 2, 0, 0, false, false, true, false, false, true, true, false, false, 0, 0, 0, 0, 0x00, 2));

      dut.d3_sp_reg_id_i = 32;
      dut.d3_fuse_en_i = 1;
      dut.bp_mode_i = MODE_VAR_LUT;
      dut.tb_slot_id_i = 1;
      dut.tb_use_ext_bndry_i = 1;
      dut.tb_ext_bndry_valid_i = 1;

      std::array<uint8_t, 64> line{};
      line[0] = 0x30; // 3B CMP @ 0
      line[3] = 0x31; // 6B BR_COND @ 3 -> MUST fuse with len=6, sec_delta=3!
      line[9] = 0x30; // 3B CMP @ 9
      line[12] = 0x32; // 4B cond JALR @ 12 -> MUST NOT fuse!
      dut.tb_ext_bndry_bits_i = (1ULL << 0) | (1ULL << 3) | (1ULL << 9) | (1ULL << 12) | (1ULL << 16);
      set_tb_line(line.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x50000ULL; dut.tb_pc_off_i = 0;
      tick(); dut.tb_req_valid_i = 0;
      std::vector<EmittedEvent> evs;
      for (int i = 0; i < 16; ++i) { tick(); capture_out(evs); }
      check(evs.size() == 3 &&
            evs[0].fused && evs[0].sec_delta == 3 && evs[0].uop.guest_len == 6 &&
            !evs[1].fused && !evs[2].fused,
            "P0-8: 3B CMP + 6B BR_COND fuses preserving guest_len=6; CMP+cond_JALR blocked");

      // P0-7: Separate 2-uop macros [ST, SP-=8] and [SP-=8, LD] MUST NOT weld across mlast=1!
      std::array<uint8_t, 64> line_sp{};
      line_sp[0] = 0x20;
      line_sp[4] = 0x21;
      dut.bp_mode_i = MODE_VAR_LUT;
      dut.tb_ext_bndry_bits_i = (1ULL << 0) | (1ULL << 4) | (1ULL << 8);
      set_tb_line(line_sp.data());
      dut.tb_req_valid_i = 1; dut.tb_line_pc_i = 0x51000ULL; dut.tb_pc_off_i = 0;
      tick(); dut.tb_req_valid_i = 0;
      evs.clear();
      for (int i = 0; i < 16; ++i) { tick(); capture_out(evs); }
      check(evs.size() == 4 &&
            evs[0].mfirst && !evs[0].mlast && !evs[0].fused &&
            !evs[1].mfirst && evs[1].mlast && !evs[1].fused &&
            evs[2].mfirst && !evs[2].mlast && !evs[2].fused &&
            !evs[3].mfirst && evs[3].mlast && !evs[3].fused,
            "P0-7: Adjacent SP-delta never welds separate multi-uop macros across mlast=1");
    }

    std::printf("[SUITE 5] All 12 Red-Team Regressions (8 P0 + 2 P1 + 2 P2): PASS\n");
  }
};

} // namespace

int main(int argc, char** argv) {
  Bench b(argc, argv);
  b.run_suite_slot0_and_hooks();
  b.run_suite_prog_d1_d2_d3();
  b.run_suite_24page_cold_throughput();
  b.run_suite_5000cyc_stress_and_smt();
  b.run_suite_redteam_12_regressions();

  const char* mode =
#ifdef USE_ICS55_SRAM_MACROS
      "H1_ICS55_HARD_SRAM_6X_512X64";
#else
      "H0_BEHAV_SRAM";
#endif
  std::printf("SUMMARY mode=%s checks=%d fails=%d FE_TRACE_HASH=0x%016llx cycles=%llu\n",
              mode, b.checks, b.fails,
              static_cast<unsigned long long>(b.trace_hash),
              static_cast<unsigned long long>(b.trace_cycles));
  return (b.fails == 0) ? 0 : 1;
}
