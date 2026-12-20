// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_v31_p2a_fe_blocks.cpp -- Exhaustive Unit Testbench for W4 Chimera-Omni
// v3.1 Phase 2A Shared-Track Frontend Blocks:
//   1. mosaic_slot0_hook_cam     (16-entry priority/priv/sticky-lock CAM)
//   2. mosaic_chimera_bndry_predec (4-beat streaming, 2x 512x64 SRAM, SMC/slot)
//   3. mosaic_chimera_d0_slicer  (4-wide FFS, 1..14B straddle, Trap-2 repair)
//   4. mosaic_chimera_microstate (Stack-RAT, pred_mask, defer_ctrl, O(1) ckpt)
//
// Builds and runs identically in BOTH H0 (behavioral 1RW SRAM) and H1
// (`-DUSE_ICS55_SRAM_MACROS` + official `ics55_ecos_sram_512x64_m4.v`), emitting
// a deterministic cycle-by-cycle FNV-1a trace digest (`BNDRY_TRACE_HASH`) to
// prove 100% cycle-exact, bit-exact H0 == H1 parity.
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "Vtb_w4_v31_p2a_fe_blocks_top.h"
#include "verilated.h"

namespace {

constexpr uint8_t MODE_FIXED32    = 0;
constexpr uint8_t MODE_FIXED16    = 1;
constexpr uint8_t MODE_VAR_LUT    = 2;
constexpr uint8_t MODE_FIXED32_BE = 3;

constexpr uint8_t SRAT_NOP     = 0;
constexpr uint8_t SRAT_PUSH    = 1;
constexpr uint8_t SRAT_POP     = 2;
constexpr uint8_t SRAT_SWAP    = 3;
constexpr uint8_t SRAT_SET_TAG = 4;

constexpr uint8_t make_desc(bool is_pfx, bool has_aux, uint8_t base_len) {
  return static_cast<uint8_t>((is_pfx ? 0x20U : 0U) |
                              (has_aux ? 0x10U : 0U) |
                              (base_len & 0x0FU));
}

struct GoldenLen {
  bool known;
  uint8_t len;
};

uint8_t clamp15(unsigned v) {
  if (v >= 15U) return 15U;
  if (v == 0U) return 1U;
  return static_cast<uint8_t>(v);
}

uint8_t sat15(unsigned v) {
  return (v >= 15U) ? 15U : static_cast<uint8_t>(v);
}

GoldenLen golden_var_len(const std::vector<uint8_t>& buf, size_t pos,
                         const std::array<uint8_t, 256>& lut) {
  size_t avail = (pos < buf.size()) ? (buf.size() - pos) : 0;
  unsigned pcnt = 0;
  unsigned pext = 0;
  for (unsigned p = 0; p < 5; ++p) {
    if (p >= avail) {
      return {false, 15};
    }
    uint8_t d = lut[buf[pos + p]];
    bool is_pfx = ((d >> 5) & 1U) != 0U;
    bool has_aux = ((d >> 4) & 1U) != 0U;
    uint8_t braw = d & 0x0FU;
    if (is_pfx && p < 4) {
      pcnt += 1U;
      pext = sat15(pext + braw);
    } else {
      uint8_t base = (braw == 0U) ? 1U : braw;
      uint8_t base_aux = (base < 2U) ? 2U : base;
      if (!is_pfx && has_aux) {
        if (p + 1 >= avail) {
          return {false, 15};
        }
        uint8_t btot = clamp15(pcnt + base_aux + pext);
        uint8_t aux_add = lut[buf[pos + p + 1]] & 0x0FU;
        return {true, clamp15(btot + aux_add)};
      }
      return {true, clamp15(pcnt + base + pext)};
    }
  }
  return {true, 1};
}

uint64_t golden_bndry_64(const std::array<uint8_t, 64>& line, uint8_t mode,
                         const std::array<uint8_t, 256>& lut) {
  if (mode == MODE_FIXED32 || mode == MODE_FIXED32_BE) {
    return 0x1111111111111111ULL;
  }
  if (mode == MODE_FIXED16) {
    return 0x5555555555555555ULL;
  }
  std::vector<uint8_t> v(line.begin(), line.end());
  uint64_t mask = 0;
  size_t pos = 0;
  while (pos < 64) {
    mask |= (1ULL << pos);
    GoldenLen gl = golden_var_len(v, pos, lut);
    if (!gl.known) break;
    pos += gl.len;
  }
  return mask;
}

uint64_t fnv1a_mix(uint64_t h, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    h ^= (v >> (i * 8)) & 0xFFULL;
    h *= 1099511628211ULL;
  }
  return h;
}

struct XorShift64 {
  uint64_t s = 0xCAFEBABE12345678ULL;
  uint64_t next() {
    uint64_t x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    s = x;
    return x;
  }
};

struct Bench {
  VerilatedContext ctx;
  Vtb_w4_v31_p2a_fe_blocks_top dut;
  int checks = 0;
  int fails = 0;
  uint64_t bndry_trace_hash = 14695981039346656037ULL;
  uint64_t bndry_trace_cycles = 0;
  bool record_bndry_trace = false;
  std::array<uint8_t, 256> sw_lut{};

  Bench(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_all_inputs();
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
    if (record_bndry_trace) {
      uint64_t sample =
          (static_cast<uint64_t>(dut.bp_rd_ready_o & 1U) << 0) |
          (static_cast<uint64_t>(dut.bp_rd_valid_o & 1U) << 1) |
          (static_cast<uint64_t>(dut.bp_repair_ready_o & 1U) << 2) |
          (static_cast<uint64_t>(dut.bp_active_slot_id_o & 7U) << 3);
      bndry_trace_hash = fnv1a_mix(bndry_trace_hash, sample);
      bndry_trace_hash = fnv1a_mix(bndry_trace_hash, dut.bp_rd_bndry_bits_o);
      ++bndry_trace_cycles;
    }
  }

  void reset_dut() {
    clear_all_inputs();
    dut.rst_n_i = 0;
    tick();
    tick();
    dut.rst_n_i = 1;
    dut.eval();
    sw_lut.fill(0);
  }

  void clear_all_inputs() {
    // Hook CAM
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
    dut.hk_insn_valid_i = 0;
    for (int i = 0; i < 4; ++i) dut.hk_insn_i[i] = 0;
    dut.hk_priv_i = 0;

    // Bndry predec
    dut.bp_mode_i = 0;
    dut.bp_lut_we_i = 0;
    dut.bp_lut_addr_i = 0;
    dut.bp_lut_wdata_i = 0;
    dut.bp_refill_valid_i = 0;
    dut.bp_refill_beat_i = 0;
    dut.bp_refill_line_idx_i = 0;
    for (int i = 0; i < 4; ++i) dut.bp_refill_data_i[i] = 0;
    dut.bp_refill_slot_id_i = 0;
    dut.bp_slot_switch_i = 0;
    dut.bp_slot_switch_id_i = 0;
    dut.bp_flush_all_i = 0;
    dut.bp_smc_inv_valid_i = 0;
    dut.bp_smc_inv_line_idx_i = 0;
    dut.bp_repair_valid_i = 0;
    dut.bp_repair_line_idx_i = 0;
    dut.bp_repair_bndry_bits_i = 0;
    dut.bp_rd_en_i = 0;
    dut.bp_rd_line_idx_i = 0;
    dut.bp_rd_slot_id_i = 0;

    // D0 slicer
    dut.d0_use_bp_bndry_i = 0;
    for (int i = 0; i < 16; ++i) dut.d0_line_data_i[i] = 0;
    dut.d0_pc_off_i = 0;
    dut.d0_bndry_valid_i = 0;
    dut.d0_bndry_bits_i = 0;
    dut.d0_mode_i = 0;
    dut.d0_endian_swap_i = 0;
    dut.d0_prev_strad_valid_i = 0;
    for (int i = 0; i < 4; ++i) dut.d0_prev_strad_bytes_i[i] = 0;
    dut.d0_prev_strad_len_i = 0;
    dut.d0_prev_strad_need_i = 0;

    // Microstate
    dut.ms_advance_i = 0;
    dut.ms_flush_i = 0;
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_id_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;
    dut.ms_ckpt_save_lane_i = 0;
    dut.ms_ckpt_restore_i = 0;
    dut.ms_ckpt_restore_id_i = 0;
    dut.ms_srat_cmt_we_i = 0;
    dut.ms_srat_cmt_top_i = 0;
    dut.ms_srat_cmt_tag_word_i = 0xFFFFU;
    dut.ms_srat_cmt_reg_map_i = 0;
    dut.ms_lane_valid_i = 0;
    dut.ms_srat_op_i = 0;
    dut.ms_srat_idx_i = 0;
    dut.ms_srat_tag_i = 0;
    dut.ms_srat_src0_idx_i = 0;
    dut.ms_srat_src1_idx_i = 0;
    dut.ms_pred_load_i = 0;
    dut.ms_pred_load_cnt_i = 0;
    dut.ms_pred_load_mask_i = 0;
    dut.ms_pred_load_cond_i = 0;
    dut.ms_has_delay_slot_i = 0;
    dut.ms_in_is_branch_i = 0;
    for (int i = 0; i < 8; ++i) {
      dut.ms_in_pc_i[i] = 0;
      dut.ms_in_payload_i[i] = 0;
    }
  }

  // Helpers for packed Verilator bitfields
  void set_hk_insn(int lane, uint32_t insn) {
    dut.hk_insn_i[lane] = insn;
  }
  uint8_t get_hk_slot(int lane) const {
    return static_cast<uint8_t>((dut.hk_target_slot_o >> (lane * 2)) & 0x3U);
  }
  uint16_t get_hk_tag(int lane) const {
    return static_cast<uint16_t>((dut.hk_rule_tag_o >> (lane * 10)) & 0x3FFU);
  }
  uint8_t get_hk_idx(int lane) const {
    return static_cast<uint8_t>((dut.hk_match_idx_o >> (lane * 4)) & 0xFU);
  }

  void set_bp_lut(uint8_t addr, uint8_t desc) {
    sw_lut[addr] = desc;
    dut.bp_lut_we_i = 1;
    dut.bp_lut_addr_i = addr;
    dut.bp_lut_wdata_i = desc & 0x3FU;
    tick();
    dut.bp_lut_we_i = 0;
  }

  void set_line512(const std::array<uint8_t, 64>& line) {
    for (int w = 0; w < 16; ++w) {
      uint32_t v = static_cast<uint32_t>(line[w * 4 + 0]) |
                   (static_cast<uint32_t>(line[w * 4 + 1]) << 8) |
                   (static_cast<uint32_t>(line[w * 4 + 2]) << 16) |
                   (static_cast<uint32_t>(line[w * 4 + 3]) << 24);
      dut.d0_line_data_i[w] = v;
    }
  }

  void refill_line(uint16_t line_idx, const std::array<uint8_t, 64>& line,
                   uint8_t mode, uint8_t slot_id) {
    dut.bp_mode_i = mode;
    dut.bp_refill_line_idx_i = line_idx;
    dut.bp_refill_slot_id_i = slot_id;
    for (int beat = 0; beat < 4; ++beat) {
      dut.bp_refill_valid_i = 1;
      dut.bp_refill_beat_i = beat;
      for (int w = 0; w < 4; ++w) {
        int off = beat * 16 + w * 4;
        uint32_t v = static_cast<uint32_t>(line[off + 0]) |
                     (static_cast<uint32_t>(line[off + 1]) << 8) |
                     (static_cast<uint32_t>(line[off + 2]) << 16) |
                     (static_cast<uint32_t>(line[off + 3]) << 24);
        dut.bp_refill_data_i[w] = v;
      }
      tick();
    }
    dut.bp_refill_valid_i = 0;
  }

  void read_bndry(uint16_t line_idx, uint8_t slot_id, bool& out_valid, uint64_t& out_bits) {
    dut.bp_rd_en_i = 1;
    dut.bp_rd_line_idx_i = line_idx;
    dut.bp_rd_slot_id_i = slot_id;
    tick();
    dut.bp_rd_en_i = 0;
    out_valid = (dut.bp_rd_valid_o != 0);
    out_bits = dut.bp_rd_bndry_bits_o;
  }

  uint8_t d0_lane_off(int lane) const {
    return static_cast<uint8_t>((dut.d0_out_off_o >> (lane * 6)) & 0x3FU);
  }
  uint8_t d0_lane_len(int lane) const {
    return static_cast<uint8_t>((dut.d0_out_len_o >> (lane * 4)) & 0xFU);
  }
  uint8_t d0_lane_byte(int lane, int byte_idx) const {
    int word = lane * 4 + (byte_idx >> 2);
    int sh = (byte_idx & 3) * 8;
    return static_cast<uint8_t>((dut.d0_out_bytes_o[word] >> sh) & 0xFFU);
  }
  uint8_t d0_strad_byte(int byte_idx) const {
    int word = byte_idx >> 2;
    int sh = (byte_idx & 3) * 8;
    return static_cast<uint8_t>((dut.d0_strad_bytes_o[word] >> sh) & 0xFFU);
  }
  void set_d0_prev_strad(bool valid, const std::array<uint8_t, 15>& bytes,
                         uint8_t len, uint8_t need) {
    dut.d0_prev_strad_valid_i = valid ? 1 : 0;
    dut.d0_prev_strad_len_i = len & 0xFU;
    dut.d0_prev_strad_need_i = need & 0xFU;
    for (int w = 0; w < 4; ++w) dut.d0_prev_strad_bytes_i[w] = 0;
    for (int k = 0; k < 15; ++k) {
      dut.d0_prev_strad_bytes_i[k >> 2] |= (static_cast<uint32_t>(bytes[k]) << ((k & 3) * 8));
    }
  }

  // Microstate helpers
  void set_ms_srat_lane(int lane, uint8_t op, uint8_t idx, uint8_t tag,
                        uint8_t src0, uint8_t src1) {
    dut.ms_srat_op_i = (dut.ms_srat_op_i & ~(0x7U << (lane * 3))) | ((op & 0x7U) << (lane * 3));
    dut.ms_srat_idx_i = (dut.ms_srat_idx_i & ~(0x7U << (lane * 3))) | ((idx & 0x7U) << (lane * 3));
    dut.ms_srat_tag_i = (dut.ms_srat_tag_i & ~(0x3U << (lane * 2))) | ((tag & 0x3U) << (lane * 2));
    dut.ms_srat_src0_idx_i = (dut.ms_srat_src0_idx_i & ~(0x7U << (lane * 3))) | ((src0 & 0x7U) << (lane * 3));
    dut.ms_srat_src1_idx_i = (dut.ms_srat_src1_idx_i & ~(0x7U << (lane * 3))) | ((src1 & 0x7U) << (lane * 3));
  }
  uint8_t get_ms_src0_phys(int lane) const {
    return static_cast<uint8_t>((dut.ms_srat_src0_phys_o >> (lane * 3)) & 0x7U);
  }
  uint8_t get_ms_src1_phys(int lane) const {
    return static_cast<uint8_t>((dut.ms_srat_src1_phys_o >> (lane * 3)) & 0x7U);
  }
  uint8_t get_ms_dst_phys(int lane) const {
    return static_cast<uint8_t>((dut.ms_srat_dst_phys_o >> (lane * 3)) & 0x7U);
  }
  uint8_t get_ms_src0_tag(int lane) const {
    return static_cast<uint8_t>((dut.ms_srat_src0_tag_o >> (lane * 2)) & 0x3U);
  }
  uint8_t get_ms_reg_map(int slot) const {
    return static_cast<uint8_t>((dut.ms_srat_reg_map_o >> (slot * 3)) & 0x7U);
  }
  void set_ms_pred_lane(int lane, bool load, uint8_t cnt, uint8_t mask, uint8_t cond) {
    if (load) dut.ms_pred_load_i |= (1U << lane);
    else dut.ms_pred_load_i &= ~(1U << lane);
    dut.ms_pred_load_cnt_i = (dut.ms_pred_load_cnt_i & ~(0x7U << (lane * 3))) | ((cnt & 0x7U) << (lane * 3));
    dut.ms_pred_load_mask_i = (dut.ms_pred_load_mask_i & ~(0xFFU << (lane * 8))) | (static_cast<uint32_t>(mask) << (lane * 8));
    dut.ms_pred_load_cond_i = (dut.ms_pred_load_cond_i & ~(0xFU << (lane * 4))) | ((cond & 0xFU) << (lane * 4));
  }
  uint8_t get_ms_pred_cond(int lane) const {
    return static_cast<uint8_t>((dut.ms_out_pred_cond_o >> (lane * 4)) & 0xFU);
  }
  void set_ms_pc(int lane, uint64_t pc) {
    dut.ms_in_pc_i[lane * 2] = static_cast<uint32_t>(pc & 0xFFFFFFFFULL);
    dut.ms_in_pc_i[lane * 2 + 1] = static_cast<uint32_t>(pc >> 32);
  }
  void set_ms_payload(int lane, uint64_t pay) {
    dut.ms_in_payload_i[lane * 2] = static_cast<uint32_t>(pay & 0xFFFFFFFFULL);
    dut.ms_in_payload_i[lane * 2 + 1] = static_cast<uint32_t>(pay >> 32);
  }
  uint64_t get_ms_out_pc(int lane) const {
    return static_cast<uint64_t>(dut.ms_out_pc_o[lane * 2]) |
           (static_cast<uint64_t>(dut.ms_out_pc_o[lane * 2 + 1]) << 32);
  }
  uint64_t get_ms_out_payload(int lane) const {
    return static_cast<uint64_t>(dut.ms_out_payload_o[lane * 2]) |
           (static_cast<uint64_t>(dut.ms_out_payload_o[lane * 2 + 1]) << 32);
  }
  uint64_t get_ms_bd_bpc(int lane) const {
    return static_cast<uint64_t>(dut.ms_bd_branch_pc_o[lane * 2]) |
           (static_cast<uint64_t>(dut.ms_bd_branch_pc_o[lane * 2 + 1]) << 32);
  }

  // =========================================================================
  // Suite 1: mosaic_slot0_hook_cam
  // =========================================================================
  void test_hook_cam() {
    reset_dut();
    check(dut.hk_cfg_locked_o == 0, "hook: unlocked after reset");

    // Empty CAM must miss on all 4 lanes and all 4 privilege levels
    dut.hk_insn_valid_i = 0xF;
    for (int l = 0; l < 4; ++l) set_hk_insn(l, 0x0000000BULL + l * 0x100);
    for (int p = 0; p < 4; ++p) {
      dut.hk_priv_i = p;
      dut.eval();
      check(dut.hk_hit_o == 0, "hook: empty CAM never hits");
    }

    auto write_entry = [&](uint8_t idx, bool valid, uint32_t mask, uint32_t match,
                           uint8_t slot, uint16_t tag, bool allow_u, bool allow_s,
                           bool lock = false) {
      dut.hk_cfg_we_i = 1;
      dut.hk_cfg_idx_i = idx;
      dut.hk_cfg_valid_i = valid ? 1 : 0;
      dut.hk_cfg_mask_i = mask;
      dut.hk_cfg_match_i = match;
      dut.hk_cfg_target_slot_i = slot;
      dut.hk_cfg_rule_tag_i = tag;
      dut.hk_cfg_allow_u_i = allow_u ? 1 : 0;
      dut.hk_cfg_allow_s_i = allow_s ? 1 : 0;
      dut.hk_cfg_lock_i = lock ? 1 : 0;
      tick();
      dut.hk_cfg_we_i = 0;
      dut.hk_cfg_lock_i = 0;
    };

    // Populate all 16 entries with overlapping & non-overlapping rules
    // Entry 0: exact match 0x1234500B (U-only, slot 1, tag 0x100)
    write_entry(0, true, 0xFFFFFFFFU, 0x1234500BU, 1, 0x100, true, false);
    // Entry 3: low-7b opcode 0x0B (U+S, slot 2, tag 0x103) -> overlaps entry 0
    write_entry(3, true, 0x0000007FU, 0x0000000BU, 2, 0x103, true, true);
    // Entry 4: low-7b opcode 0x0B (S-only, slot 3, tag 0x104) -> crosses 4x4 group boundary
    write_entry(4, true, 0x0000007FU, 0x0000000BU, 3, 0x104, false, true);
    // Entry 7: low-7b 0x2B (S-only, slot 1, tag 0x207)
    write_entry(7, true, 0x0000007FU, 0x0000002BU, 1, 0x207, false, true);
    // Entry 11: low-7b 0x5B (U-only, slot 2, tag 0x2AB)
    write_entry(11, true, 0x0000007FU, 0x0000005BU, 2, 0x2AB, true, false);
    // Entry 14: low-7b 0x7B (allow_u=0, allow_s=0 -> disabled)
    write_entry(14, true, 0x0000007FU, 0x0000007BU, 3, 0x3EE, false, false);
    // Entry 15: wildcard mask 0x00000003 == 0x03 (U+S, slot 3, tag 0x3FF) -> lowest priority
    write_entry(15, true, 0x00000003U, 0x00000003U, 3, 0x3FF, true, true);

    // 4-wide lookup in U-mode (priv=0):
    //   lane 0: 0x1234500B -> matches 0, 3, 15 -> lowest idx 0 (slot 1, tag 0x100)
    //   lane 1: 0xAAAA000B -> matches 3, 15 -> lowest idx 3 (slot 2, tag 0x103)
    //   lane 2: 0xBBBB005B -> matches 11, 15 -> lowest idx 11 (slot 2, tag 0x2AB)
    //   lane 3: 0xCCCC007B -> entry 14 disabled, matches 15 (slot 3, tag 0x3FF)
    dut.hk_priv_i = 0;
    dut.hk_insn_valid_i = 0xF;
    set_hk_insn(0, 0x1234500BU);
    set_hk_insn(1, 0xAAAA000BU);
    set_hk_insn(2, 0xBBBB005BU);
    set_hk_insn(3, 0xCCCC007BU);
    dut.eval();
    check(dut.hk_hit_o == 0xF, "hook: 4-wide U-mode all 4 lanes hit");
    check(get_hk_idx(0) == 0 && get_hk_slot(0) == 1 && get_hk_tag(0) == 0x100, "hook: lane0 lowest-idx 0");
    check(get_hk_idx(1) == 3 && get_hk_slot(1) == 2 && get_hk_tag(1) == 0x103, "hook: lane1 lowest-idx 3");
    check(get_hk_idx(2) == 11 && get_hk_slot(2) == 2 && get_hk_tag(2) == 0x2AB, "hook: lane2 lowest-idx 11");
    check(get_hk_idx(3) == 15 && get_hk_slot(3) == 3 && get_hk_tag(3) == 0x3FF, "hook: lane3 fallback idx 15");

    // Same 4 lanes in S-mode (priv=1):
    //   lane 0: 0x1234500B -> entry 0 is U-only, so falls to entry 3 (slot 2, tag 0x103)!
    //   lane 1: 0xAAAA002B -> matches entry 7 (S-only, slot 1, tag 0x207)
    //   lane 2: 0xBBBB005B -> entry 11 is U-only, falls to entry 15 (slot 3, tag 0x3FF)
    //   lane 3: 0xCCCC0000 -> misses even entry 15 (bits[1:0]==0)
    dut.hk_priv_i = 1;
    set_hk_insn(1, 0xAAAA002BU);
    set_hk_insn(3, 0xCCCC0000U);
    dut.eval();
    check(dut.hk_hit_o == 0x7, "hook: S-mode hits lanes 0..2, misses lane 3");
    check(get_hk_idx(0) == 3 && get_hk_slot(0) == 2 && get_hk_tag(0) == 0x103, "hook: S-mode skips U-only entry 0");
    check(get_hk_idx(1) == 7 && get_hk_slot(1) == 1 && get_hk_tag(1) == 0x207, "hook: S-mode hits S-only entry 7");
    check(get_hk_idx(2) == 15 && get_hk_slot(2) == 3 && get_hk_tag(2) == 0x3FF, "hook: S-mode skips U-only entry 11");
    check(get_hk_slot(3) == 0 && get_hk_tag(3) == 0, "hook: miss zeroes outputs");

    // In M-mode (priv=3) and reserved (priv=2): NEVER hits!
    for (int p : {2, 3}) {
      dut.hk_priv_i = p;
      dut.eval();
      check(dut.hk_hit_o == 0, "hook: fail-closed in M-mode / reserved priv");
    }

    // Disabling entry 3 reveals entry 4 in S-mode (group 0 -> group 1 priority handoff)
    write_entry(3, false, 0, 0, 0, 0, false, false);
    dut.hk_priv_i = 1;
    dut.eval();
    check(get_hk_idx(0) == 4 && get_hk_slot(0) == 3 && get_hk_tag(0) == 0x104,
          "hook: disabling entry 3 reveals group-1 entry 4");

    // insn_valid_i gating
    dut.hk_insn_valid_i = 0x5;  // lanes 0 & 2 valid only
    dut.eval();
    check(dut.hk_hit_o == 0x5, "hook: insn_valid_i masks inactive lanes");

    // Simultaneous final write (entry 5) + sticky lock!
    write_entry(5, true, 0xFFFFFFFFU, 0xDEADBEEFU, 2, 0x155, true, true, true);
    check(dut.hk_cfg_locked_o == 1, "hook: sticky lock latched");

    dut.hk_priv_i = 0;
    dut.hk_insn_valid_i = 0x1;
    set_hk_insn(0, 0xDEADBEEFU);
    dut.eval();
    check((dut.hk_hit_o & 1U) == 1 && get_hk_idx(0) == 5 && get_hk_tag(0) == 0x155,
          "hook: final write concurrent with lock committed");

    // Attempt to overwrite/clear entries 0, 4, 5, 15 while locked -> MUST ALL BE REJECTED
    for (int e = 0; e < 16; ++e) {
      write_entry(static_cast<uint8_t>(e), false, 0, 0, 0, 0, false, false, false);
    }
    check(dut.hk_cfg_locked_o == 1, "hook: sticky lock remains 1");
    dut.eval();
    check((dut.hk_hit_o & 1U) == 1 && get_hk_idx(0) == 5 && get_hk_tag(0) == 0x155,
          "hook: post-lock overwrite rejected (entry 5 intact)");
    set_hk_insn(0, 0x1234500BU);
    dut.eval();
    check((dut.hk_hit_o & 1U) == 1 && get_hk_idx(0) == 0 && get_hk_tag(0) == 0x100,
          "hook: post-lock overwrite rejected (entry 0 intact)");
  }

  // =========================================================================
  // Suite 2: mosaic_chimera_bndry_predec (+ H0 == H1 cycle-by-cycle trace)
  // =========================================================================
  void load_rich_var_lut() {
    // 100% generic software-loaded descriptor table (R01 == 0):
    //   0x00..0x0F: lengths 1..15 (0x00 -> base_len=0 -> clamped to 1)
    //   0x10..0x13: prefix bytes (is_pfx=1, extra=0)
    //   0x14..0x15: length-extending prefix bytes (is_pfx=1, extra=+2)
    //   0x20..0x27: has_aux_len=1 opcodes (base_len=2..5)
    //   0x30..0x3F: aux bytes / normal opcodes with base_len=0..15
    //   others: varied base_len 1..7
    for (int i = 0; i < 256; ++i) {
      uint8_t d = 0;
      if (i < 16) {
        d = make_desc(false, false, static_cast<uint8_t>(i));
      } else if (i >= 0x10 && i <= 0x13) {
        d = make_desc(true, false, 0);
      } else if (i == 0x14 || i == 0x15) {
        d = make_desc(true, false, 2);
      } else if (i >= 0x20 && i <= 0x27) {
        d = make_desc(false, true, static_cast<uint8_t>(2 + (i & 3)));
      } else if (i >= 0x30 && i <= 0x3F) {
        d = make_desc(false, false, static_cast<uint8_t>(i & 0xF));
      } else {
        d = make_desc(false, false, static_cast<uint8_t>(1 + (i % 7)));
      }
      set_bp_lut(static_cast<uint8_t>(i), d);
    }
  }

  void test_bndry_predec() {
    reset_dut();
    record_bndry_trace = true;

    // 1. Post-reset invalid reads must return valid=0, bits=0 (zero SRAM leakage)
    bool rv = false;
    uint64_t rb = 0;
    read_bndry(0, 0, rv, rb);
    check(!rv && rb == 0, "bndry: post-reset read line 0 invalid & zeroed");
    read_bndry(512, 0, rv, rb);
    check(!rv && rb == 0, "bndry: post-reset read line 512 (bank1) invalid & zeroed");

    // 2. FIXED32, FIXED16, FIXED32_BE across Bank 0 (0, 511) and Bank 1 (512, 1023)
    std::array<uint8_t, 64> line{};
    for (int i = 0; i < 64; ++i) line[i] = static_cast<uint8_t>(i);

    refill_line(0, line, MODE_FIXED32, 0);
    read_bndry(0, 0, rv, rb);
    check(rv && rb == 0x1111111111111111ULL, "bndry: FIXED32 bank0 line 0");

    refill_line(511, line, MODE_FIXED16, 0);
    read_bndry(511, 0, rv, rb);
    check(rv && rb == 0x5555555555555555ULL, "bndry: FIXED16 bank0 line 511");

    refill_line(512, line, MODE_FIXED32_BE, 0);
    read_bndry(512, 0, rv, rb);
    check(rv && rb == 0x1111111111111111ULL, "bndry: FIXED32_BE bank1 line 512");

    refill_line(1023, line, MODE_FIXED16, 0);
    read_bndry(1023, 0, rv, rb);
    check(rv && rb == 0x5555555555555555ULL, "bndry: FIXED16 bank1 line 1023");

    // 3. Load rich VAR_LUT and stream 32 diverse lines spanning beat boundaries 15->16, 31->32, 47->48
    load_rich_var_lut();
    XorShift64 rng;
    for (int t = 0; t < 32; ++t) {
      std::array<uint8_t, 64> vl{};
      for (int b = 0; b < 64; ++b) {
        uint64_t r = rng.next();
        // Mix prefixes, aux opcodes, 1..15B opcodes heavily around beat boundaries
        uint8_t sel = static_cast<uint8_t>(r & 7U);
        if (sel == 0) vl[b] = static_cast<uint8_t>(0x10 + ((r >> 8) % 6));
        else if (sel == 1) vl[b] = static_cast<uint8_t>(0x20 + ((r >> 8) & 7));
        else if (sel == 2) vl[b] = static_cast<uint8_t>((r >> 8) & 0xF);
        else vl[b] = static_cast<uint8_t>((r >> 8) & 0xFF);
      }
      // Explicitly craft beat-crossing prefix + aux + 15B sequences on t < 4
      if (t == 0) {
        vl[14] = 0x10; vl[15] = 0x14; vl[16] = 0x20; vl[17] = 0x34;  // crosses beat 0->1
        vl[30] = 0x10; vl[31] = 0x11; vl[32] = 0x12; vl[33] = 0x13; vl[34] = 0x10; // 5-pfx cap across beat 1->2
        vl[47] = 0x21; vl[48] = 0x35;  // opcode at 47, aux at 48 (beat 2->3)
      }
      uint16_t lidx = (t < 16) ? static_cast<uint16_t>(10 + t * 17) : static_cast<uint16_t>(520 + (t - 16) * 23);
      refill_line(lidx, vl, MODE_VAR_LUT, 0);
      read_bndry(lidx, 0, rv, rb);
      uint64_t exp = golden_bndry_64(vl, MODE_VAR_LUT, sw_lut);
      check(rv && rb == exp, "bndry: VAR_LUT 4-beat streaming matches golden");
    }

    // 4. Simultaneous cross-bank write + read (Bank 0 beat-3 write + Bank 1 read)
    std::array<uint8_t, 64> b0line{};
    b0line.fill(0x03);  // 3B insns
    uint64_t exp_b0 = golden_bndry_64(b0line, MODE_VAR_LUT, sw_lut);
    dut.bp_mode_i = MODE_VAR_LUT;
    dut.bp_refill_line_idx_i = 17;
    dut.bp_refill_slot_id_i = 0;
    for (int beat = 0; beat < 4; ++beat) {
      dut.bp_refill_valid_i = 1;
      dut.bp_refill_beat_i = beat;
      for (int w = 0; w < 4; ++w) dut.bp_refill_data_i[w] = 0x03030303U;
      if (beat == 3) {
        // Read Bank 1 line 512 simultaneously with Bank 0 line 17 commit
        dut.bp_rd_en_i = 1;
        dut.bp_rd_line_idx_i = 512;
        dut.bp_rd_slot_id_i = 0;
        dut.eval();
        check(dut.bp_rd_ready_o == 1, "bndry: cross-bank write+read has zero conflict");
      }
      tick();
    }
    dut.bp_refill_valid_i = 0;
    dut.bp_rd_en_i = 0;
    check(dut.bp_rd_valid_o == 1 && dut.bp_rd_bndry_bits_o == 0x1111111111111111ULL,
          "bndry: cross-bank simultaneous read returned exact bank1 data");
    read_bndry(17, 0, rv, rb);
    check(rv && rb == exp_b0, "bndry: cross-bank simultaneous write committed bank0 data");

    // 5. Same-line beat-3 write + simultaneous read bypass (zero bubbles!)
    for (int beat = 0; beat < 4; ++beat) {
      dut.bp_refill_valid_i = 1;
      dut.bp_refill_beat_i = beat;
      dut.bp_refill_line_idx_i = 42;
      dut.bp_refill_slot_id_i = 0;
      for (int w = 0; w < 4; ++w) dut.bp_refill_data_i[w] = 0x03030303U;
      if (beat == 3) {
        dut.bp_rd_en_i = 1;
        dut.bp_rd_line_idx_i = 42;
        dut.bp_rd_slot_id_i = 0;
        dut.eval();
        check(dut.bp_rd_ready_o == 1, "bndry: same-line write+read bypass ready");
      }
      tick();
    }
    dut.bp_refill_valid_i = 0;
    dut.bp_rd_en_i = 0;
    check(dut.bp_rd_valid_o == 1 && dut.bp_rd_bndry_bits_o == exp_b0,
          "bndry: same-line write->read bypass returns exact beat-3 data in 1 cycle");

    // 6. Same-bank different-line conflict (write Bank 0 line 43 + read Bank 0 line 42)
    for (int beat = 0; beat < 4; ++beat) {
      dut.bp_refill_valid_i = 1;
      dut.bp_refill_beat_i = beat;
      dut.bp_refill_line_idx_i = 43;
      dut.bp_refill_slot_id_i = 0;
      for (int w = 0; w < 4; ++w) dut.bp_refill_data_i[w] = 0x05050505U;
      if (beat == 3) {
        dut.bp_rd_en_i = 1;
        dut.bp_rd_line_idx_i = 42;
        dut.bp_rd_slot_id_i = 0;
        dut.eval();
        check(dut.bp_rd_ready_o == 0, "bndry: same-bank diff-line signals conflict (rd_ready=0)");
      }
      tick();
    }
    dut.bp_refill_valid_i = 0;
    dut.bp_rd_en_i = 0;
    check(dut.bp_rd_valid_o == 0 && dut.bp_rd_bndry_bits_o == 0,
          "bndry: conflicted read suppresses rd_valid_o cleanly");
    read_bndry(42, 0, rv, rb);
    check(rv && rb == exp_b0, "bndry: non-conflicted re-read of line 42 still exact");

    // 7. 1-Cycle SMC Single-Line Invalidation + Same-Cycle Read Bypass + Mid-Refill Poison
    dut.bp_smc_inv_valid_i = 1;
    dut.bp_smc_inv_line_idx_i = 42;
    tick();
    dut.bp_smc_inv_valid_i = 0;
    read_bndry(42, 0, rv, rb);
    check(!rv && rb == 0, "bndry: 1-cycle SMC invalidates target line 42");
    read_bndry(43, 0, rv, rb);
    check(rv, "bndry: 1-cycle SMC preserves untouched sibling line 43");

    // Same-cycle SMC bypass while read response exits SRAM
    dut.bp_rd_en_i = 1;
    dut.bp_rd_line_idx_i = 43;
    dut.bp_rd_slot_id_i = 0;
    tick();
    dut.bp_rd_en_i = 0;
    dut.bp_smc_inv_valid_i = 1;
    dut.bp_smc_inv_line_idx_i = 43;
    dut.eval();
    check(dut.bp_rd_valid_o == 0 && dut.bp_rd_bndry_bits_o == 0,
          "bndry: live same-cycle SMC kills returning read response");
    tick();
    dut.bp_smc_inv_valid_i = 0;

    // Mid-refill SMC poison during beat 1 of line 77
    for (int beat = 0; beat < 4; ++beat) {
      dut.bp_refill_valid_i = 1;
      dut.bp_refill_beat_i = beat;
      dut.bp_refill_line_idx_i = 77;
      dut.bp_refill_slot_id_i = 0;
      for (int w = 0; w < 4; ++w) dut.bp_refill_data_i[w] = 0x02020202U;
      dut.bp_smc_inv_valid_i = (beat == 1) ? 1 : 0;
      dut.bp_smc_inv_line_idx_i = 77;
      tick();
    }
    dut.bp_refill_valid_i = 0;
    dut.bp_smc_inv_valid_i = 0;
    read_bndry(77, 0, rv, rb);
    check(!rv, "bndry: mid-refill SMC poisons line 77 commit");

    // 8. In-Place Repair Writeback
    dut.bp_repair_valid_i = 1;
    dut.bp_repair_line_idx_i = 777;
    dut.bp_repair_bndry_bits_i = 0xA5A5F0F012345678ULL;
    tick();
    dut.bp_repair_valid_i = 0;
    read_bndry(777, 0, rv, rb);
    check(rv && rb == 0xA5A5F0F012345678ULL, "bndry: repair writeback stored & read back");

    // 9. 1-Cycle Slot Switch Invalidates All 1024 Lines & Rejects Stale Slot
    dut.bp_slot_switch_i = 1;
    dut.bp_slot_switch_id_i = 3;
    tick();
    dut.bp_slot_switch_i = 0;
    check(dut.bp_active_slot_id_o == 3, "bndry: active slot updated to 3");
    read_bndry(777, 3, rv, rb);
    check(!rv, "bndry: slot_switch clears all 1024 valid bits in 1 cycle (line 777)");
    read_bndry(512, 3, rv, rb);
    check(!rv, "bndry: slot_switch clears all 1024 valid bits in 1 cycle (line 512)");
    read_bndry(0, 0, rv, rb);
    check(!rv, "bndry: slot_switch clears line 0 even under old slot 0");

    // Refill under stale slot 0 while active slot is 3 -> MUST be rejected
    refill_line(100, b0line, MODE_FIXED32, 0);
    read_bndry(100, 3, rv, rb);
    check(!rv, "bndry: stale slot refill rejected");
    // Refill under active slot 3 -> succeeds, but read with wrong slot 2 fails
    refill_line(100, b0line, MODE_FIXED32, 3);
    read_bndry(100, 2, rv, rb);
    check(!rv, "bndry: read with mismatched slot_id returns invalid");
    read_bndry(100, 3, rv, rb);
    check(rv && rb == 0x1111111111111111ULL, "bndry: read with matching slot_id=3 succeeds");

    // 10. Full flush clears everything
    dut.bp_flush_all_i = 1;
    tick();
    dut.bp_flush_all_i = 0;
    read_bndry(100, 3, rv, rb);
    check(!rv, "bndry: flush_all clears valid bits in 1 cycle");

    record_bndry_trace = false;
  }

  // =========================================================================
  // Suite 3: mosaic_chimera_d0_slicer (4-wide FFS, 1..14B straddle, Trap-2)
  // =========================================================================
  void test_d0_slicer() {
    reset_dut();
    load_rich_var_lut();

    // 1. FIXED32 / FIXED32_BE / FIXED16 + endian swap + unaligned straddle
    std::array<uint8_t, 64> line{};
    for (int i = 0; i < 64; ++i) line[i] = static_cast<uint8_t>(0xA0 + i);
    set_line512(line);
    dut.d0_use_bp_bndry_i = 0;
    dut.d0_bndry_valid_i = 0;
    dut.d0_bndry_bits_i = 0;
    dut.d0_prev_strad_valid_i = 0;

    // FIXED32 little-endian
    dut.d0_mode_i = MODE_FIXED32;
    dut.d0_endian_swap_i = 0;
    dut.d0_pc_off_i = 0;
    dut.eval();
    check(dut.d0_out_valid_o == 0xF && dut.d0_next_off_o == 16 && !dut.d0_line_done_o,
          "d0: FIXED32 slices 4 insns from off 0 -> next 16");
    check(d0_lane_byte(0, 0) == 0xA0 && d0_lane_byte(0, 3) == 0xA3, "d0: FIXED32 LE byte order");

    // FIXED32_BE big-endian byte swap
    dut.d0_mode_i = MODE_FIXED32_BE;
    dut.eval();
    check(d0_lane_byte(0, 0) == 0xA3 && d0_lane_byte(0, 1) == 0xA2 &&
          d0_lane_byte(0, 2) == 0xA1 && d0_lane_byte(0, 3) == 0xA0,
          "d0: FIXED32_BE swaps 32b word");

    // FIXED16 + endian_swap_i=1
    dut.d0_mode_i = MODE_FIXED16;
    dut.d0_endian_swap_i = 1;
    dut.d0_pc_off_i = 0;
    dut.eval();
    check(dut.d0_out_valid_o == 0xF && dut.d0_next_off_o == 8, "d0: FIXED16 4-wide -> next 8");
    check(d0_lane_byte(0, 0) == 0xA1 && d0_lane_byte(0, 1) == 0xA0 && d0_lane_len(0) == 2,
          "d0: FIXED16 endian swap");

    // Unaligned FIXED32 straddle at pc_off=62 -> 2 tail bytes + need 2 -> splice with next line
    dut.d0_mode_i = MODE_FIXED32;
    dut.d0_endian_swap_i = 0;
    dut.d0_pc_off_i = 62;
    dut.eval();
    check(dut.d0_out_valid_o == 0 && dut.d0_strad_valid_o == 1 &&
          dut.d0_strad_len_o == 2 && dut.d0_strad_need_o == 2 &&
          dut.d0_next_off_o == 64 && dut.d0_line_done_o == 1,
          "d0: FIXED32 unaligned straddle at 62");
    std::array<uint8_t, 15> st_bytes{};
    for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
    std::array<uint8_t, 64> line2{};
    for (int i = 0; i < 64; ++i) line2[i] = static_cast<uint8_t>(0x10 + i);
    set_line512(line2);
    set_d0_prev_strad(true, st_bytes, 2, 2);
    dut.d0_pc_off_i = 0;
    dut.eval();
    check(dut.d0_out_valid_o == 0xF && dut.d0_out_straddled_o == 0x1 &&
          d0_lane_off(0) == 62 && d0_lane_len(0) == 4 &&
          d0_lane_byte(0, 0) == line[62] && d0_lane_byte(0, 1) == line[63] &&
          d0_lane_byte(0, 2) == line2[0] && d0_lane_byte(0, 3) == line2[1] &&
          d0_lane_off(1) == 2 && dut.d0_next_off_o == 14,
          "d0: FIXED32 straddle splice into lane 0 + 3 more lanes in 1 cycle");
    set_d0_prev_strad(false, st_bytes, 0, 0);

    // 2. Exhaustive VAR_LUT Cross-Line Straddle Splicing for EVERY tail length 1..14!
    dut.d0_mode_i = MODE_VAR_LUT;
    dut.d0_endian_swap_i = 0;
    for (int tail = 1; tail <= 14; ++tail) {
      int total = tail + 1;
      if (total > 15) total = 15;
      int need = total - tail;
      std::array<uint8_t, 64> la{}, lb{};
      la.fill(0x01);  // 1B insns before straddle
      lb.fill(0x02);  // 2B insns after straddle
      int start_off = 64 - tail;
      // Place opcode with exact base_len = total at start_off!
      la[start_off] = static_cast<uint8_t>(total);
      for (int k = 1; k < tail; ++k) la[start_off + k] = static_cast<uint8_t>(0x70 + k);
      for (int k = 0; k < need; ++k) lb[k] = static_cast<uint8_t>(0x80 + k);

      // Refill line A into bndry_predec, slice from start_off
      refill_line(200, la, MODE_VAR_LUT, 0);
      bool rv = false;
      uint64_t rb = 0;
      read_bndry(200, 0, rv, rb);
      set_line512(la);
      dut.d0_bndry_valid_i = rv ? 1 : 0;
      dut.d0_bndry_bits_i = rb;
      dut.d0_pc_off_i = static_cast<uint8_t>(start_off);
      dut.eval();
      check(dut.d0_out_valid_o == 0 && dut.d0_strad_valid_o == 1 &&
            dut.d0_strad_len_o == tail && dut.d0_strad_need_o == need &&
            dut.d0_next_off_o == 64 && dut.d0_line_done_o == 1,
            "d0: VAR_LUT straddle tail 1..14 exact emit");

      for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
      refill_line(201, lb, MODE_VAR_LUT, 0);
      read_bndry(201, 0, rv, rb);
      set_line512(lb);
      dut.d0_bndry_valid_i = rv ? 1 : 0;
      dut.d0_bndry_bits_i = rb;
      set_d0_prev_strad(true, st_bytes, static_cast<uint8_t>(tail), static_cast<uint8_t>(need));
      dut.d0_pc_off_i = 0;
      dut.eval();
      bool bytes_ok = (dut.d0_out_valid_o & 1U) == 1 &&
                      dut.d0_out_straddled_o == 1 &&
                      d0_lane_off(0) == start_off &&
                      d0_lane_len(0) == total &&
                      d0_lane_byte(0, 0) == la[start_off];
      for (int k = 1; k < tail; ++k) {
        if (d0_lane_byte(0, k) != la[start_off + k]) bytes_ok = false;
      }
      for (int k = 0; k < need; ++k) {
        if (d0_lane_byte(0, tail + k) != lb[k]) bytes_ok = false;
      }
      check(bytes_ok, "d0: VAR_LUT straddle splice bytes 100% exact for tail 1..14");
      set_d0_prev_strad(false, st_bytes, 0, 0);
    }

    // 3. Unknown-Need Prefix & Aux Cross-Line Straddles (straddle_need_o == 0 -> splice_win!)
    {
      std::array<uint8_t, 64> la{}, lb{};
      la.fill(0x01);
      lb.fill(0x02);
      // Bytes 62, 63 are prefixes (0x10 extra=0, 0x14 extra=+2); lb[0] is opcode 0x03 (base=3) -> total = 2 + 3 + 2 = 7B!
      la[62] = 0x10;
      la[63] = 0x14;
      lb[0] = 0x03;
      lb[1] = 0xD1; lb[2] = 0xD2; lb[3] = 0xD3; lb[4] = 0xD4;
      refill_line(210, la, MODE_VAR_LUT, 0);
      bool rv = false; uint64_t rb = 0;
      read_bndry(210, 0, rv, rb);
      set_line512(la);
      dut.d0_bndry_valid_i = 1; dut.d0_bndry_bits_i = rb;
      dut.d0_pc_off_i = 62;
      dut.eval();
      check(dut.d0_strad_valid_o == 1 && dut.d0_strad_len_o == 2 && dut.d0_strad_need_o == 0,
            "d0: prefix straddle emits unknown-need (need=0)");
      for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
      set_line512(lb);
      dut.d0_bndry_valid_i = 0; dut.d0_bndry_bits_i = 0;
      set_d0_prev_strad(true, st_bytes, 2, 0);
      dut.d0_pc_off_i = 0;
      dut.eval();
      check((dut.d0_out_valid_o & 1U) == 1 && d0_lane_len(0) == 7 &&
            d0_lane_byte(0, 0) == 0x10 && d0_lane_byte(0, 1) == 0x14 &&
            d0_lane_byte(0, 2) == 0x03 && d0_lane_byte(0, 6) == 0xD4,
            "d0: prefix unknown-need straddle resolved cleanly on next line");

      // Aux-byte straddle: la[63] = 0x20 (has_aux=1, base=2), lb[0] = 0x33 (aux_add=3) -> total = 2 + 3 = 5B!
      la[63] = 0x20;
      lb[0] = 0x33; lb[1] = 0xE1; lb[2] = 0xE2; lb[3] = 0xE3;
      set_d0_prev_strad(false, st_bytes, 0, 0);
      refill_line(211, la, MODE_VAR_LUT, 0);
      read_bndry(211, 0, rv, rb);
      set_line512(la);
      dut.d0_bndry_valid_i = 1; dut.d0_bndry_bits_i = rb;
      dut.d0_pc_off_i = 63;
      dut.eval();
      check(dut.d0_strad_valid_o == 1 && dut.d0_strad_len_o == 1 && dut.d0_strad_need_o == 0,
            "d0: aux-byte straddle emits unknown-need (need=0)");
      for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
      set_line512(lb);
      dut.d0_bndry_valid_i = 0;
      set_d0_prev_strad(true, st_bytes, 1, 0);
      dut.d0_pc_off_i = 0;
      dut.eval();
      check((dut.d0_out_valid_o & 1U) == 1 && d0_lane_len(0) == 5 &&
            d0_lane_byte(0, 0) == 0x20 && d0_lane_byte(0, 1) == 0x33 &&
            d0_lane_byte(0, 4) == 0xE3,
            "d0: aux-byte unknown-need straddle resolved cleanly on next line");
      set_d0_prev_strad(false, st_bytes, 0, 0);
    }

    // 4. Trap-2 Overlapping Mid-Instruction Jump Fallback + In-Place Repair -> Full 4-Wide FFS!
    {
      // Craft a 64B line where scanning from byte 0 sees 5B insns (0, 5, 10, 15, ...),
      // while jumping to mid-instruction byte 2 sees:
      //   off=2: len 3 (2..4) -> off=5 (converges onto existing bndry_bits[5]==1? Wait: test BOTH
      //   immediate convergence AND multi-step repair!)
      // Let's test non-converging first: off=2 -> len 2 (off=4) -> len 3 (off=7) -> len 2 (off=9) -> len 3 (off=12)
      std::array<uint8_t, 64> ov{};
      ov.fill(0x01);
      // From byte 0: 0..4 (5B), 5..9 (5B), 10..14 (5B), 15..19 (5B)...
      for (int p = 0; p < 60; p += 5) ov[p] = 0x05;
      // Inside those 5B insns, place overlapping opcodes at offsets 2, 4, 7, 9, 12!
      ov[2] = 0x02;  // 2..3 (2B) -> lands at 4
      ov[4] = 0x03;  // 4..6 (3B) -> lands at 7
      ov[7] = 0x02;  // 7..8 (2B) -> lands at 9
      ov[9] = 0x03;  // 9..11 (3B) -> lands at 12
      ov[12] = 0x03; // 12..14 (3B) -> lands at 15 (CONVERGES onto existing 15!)

      refill_line(300, ov, MODE_VAR_LUT, 0);
      bool rv = false; uint64_t rb = 0;
      read_bndry(300, 0, rv, rb);
      check(rv && ((rb & (1ULL << 0)) != 0) && ((rb & (1ULL << 2)) == 0) && ((rb & (1ULL << 5)) != 0),
            "d0-trap2: initial predecode marks 0, 5, 10, 15 (not 2)");

      // Jump to mid-instruction pc_off = 2!
      set_line512(ov);
      dut.d0_use_bp_bndry_i = 0;
      dut.d0_bndry_valid_i = 1;
      dut.d0_bndry_bits_i = rb;
      dut.d0_pc_off_i = 2;
      dut.eval();
      check(dut.d0_out_valid_o == 0x3 && d0_lane_off(0) == 2 && d0_lane_len(0) == 2 &&
            d0_lane_off(1) == 4 && d0_lane_len(1) == 3 && dut.d0_next_off_o == 7 &&
            dut.d0_repair_valid_o == 1,
            "d0-trap2: overlapping jump at off=2 falls back to 2-wide LenLUT + emits repair");
      uint64_t rep1 = dut.d0_repair_bndry_bits_o;
      check(((rep1 & (1ULL << 0)) == 0) && ((rep1 & (1ULL << 2)) != 0) && ((rep1 & (1ULL << 4)) != 0),
            "d0-trap2: repair clears overlapped bit 0 and marks 2 & 4");

      // Write repair1 into bndry_predec!
      dut.bp_repair_valid_i = 1;
      dut.bp_repair_line_idx_i = 300;
      dut.bp_repair_bndry_bits_i = rep1;
      tick();
      dut.bp_repair_valid_i = 0;
      read_bndry(300, 0, rv, rb);
      check(rv && rb == rep1, "d0-trap2: repair1 installed in bndry_predec");

      // Continue slicing from off=7 -> repairs 7 & 9!
      dut.d0_bndry_valid_i = 1;
      dut.d0_bndry_bits_i = rb;
      dut.d0_pc_off_i = 7;
      dut.eval();
      check(dut.d0_out_valid_o == 0x3 && d0_lane_off(0) == 7 && d0_lane_len(0) == 2 &&
            d0_lane_off(1) == 9 && d0_lane_len(1) == 3 && dut.d0_next_off_o == 12 &&
            dut.d0_repair_valid_o == 1,
            "d0-trap2: continuation at off=7 slices 7, 9 + emits repair2");
      uint64_t rep2 = dut.d0_repair_bndry_bits_o;
      check(((rep2 & (1ULL << 2)) != 0) && ((rep2 & (1ULL << 4)) != 0) &&
            ((rep2 & (1ULL << 7)) != 0) && ((rep2 & (1ULL << 9)) != 0),
            "d0-trap2: repair2 preserves 2, 4 while adding 7, 9");

      dut.bp_repair_valid_i = 1;
      dut.bp_repair_line_idx_i = 300;
      dut.bp_repair_bndry_bits_i = rep2;
      tick();
      dut.bp_repair_valid_i = 0;
      read_bndry(300, 0, rv, rb);

      // Now jump BACK to pc_off = 2 -> MUST hit FULL 4-WIDE FFS IN 1 CYCLE (2, 4, 7, 9)!
      dut.d0_bndry_valid_i = 1;
      dut.d0_bndry_bits_i = rb;
      dut.d0_pc_off_i = 2;
      dut.eval();
      check(dut.d0_out_valid_o == 0xF && dut.d0_repair_valid_o == 0 &&
            d0_lane_off(0) == 2 && d0_lane_len(0) == 2 &&
            d0_lane_off(1) == 4 && d0_lane_len(1) == 3 &&
            d0_lane_off(2) == 7 && d0_lane_len(2) == 2 &&
            d0_lane_off(3) == 9 && d0_lane_len(3) == 3 &&
            dut.d0_next_off_o == 12,
            "d0-trap2: subsequent hit at off=2 executes at FULL 4-wide FFS speed (0 repair)");

      // Jump back to pc_off = 0 -> since bit 0 was cleanly cleared, safely gets full 5B insn (NOT truncated to 2B!)
      dut.d0_pc_off_i = 0;
      dut.eval();
      check(dut.d0_repair_valid_o == 1 && d0_lane_off(0) == 0 && d0_lane_len(0) == 5,
            "d0-trap2: jumping back to off=0 never sees truncated 2B insn");
    }

    // 5. Randomized Multi-Line Byte-Stream Conservation Torture (64 contiguous 64B lines = 4 KiB)
    {
      XorShift64 rng;
      constexpr int NLINES = 64;
      std::vector<uint8_t> mem(NLINES * 64);
      for (size_t i = 0; i < mem.size(); ++i) {
        uint64_t r = rng.next();
        uint8_t sel = static_cast<uint8_t>(r & 7U);
        if (sel == 0) mem[i] = static_cast<uint8_t>(0x10 + ((r >> 8) % 6));
        else if (sel == 1) mem[i] = static_cast<uint8_t>(0x20 + ((r >> 8) & 7));
        else if (sel == 2) mem[i] = static_cast<uint8_t>((r >> 8) & 0xF);
        else mem[i] = static_cast<uint8_t>((r >> 8) & 0xFF);
      }

      // Refill all 64 lines into bndry_predec (lines 480..543 crossing Bank 0 -> Bank 1!)
      for (int li = 0; li < NLINES; ++li) {
        std::array<uint8_t, 64> ln{};
        std::memcpy(ln.data(), &mem[li * 64], 64);
        refill_line(static_cast<uint16_t>(480 + li), ln, MODE_VAR_LUT, 0);
      }

      // Stream all 64 lines through bndry_predec -> d0_slicer, recording every emitted byte!
      std::vector<uint8_t> reconstructed;
      reconstructed.reserve(mem.size());
      bool has_strad = false;
      std::array<uint8_t, 15> st_b{};
      uint8_t st_len = 0, st_need = 0;
      uint32_t total_insns = 0;
      uint32_t total_cycles = 0;

      for (int li = 0; li < NLINES; ++li) {
        std::array<uint8_t, 64> ln{};
        std::memcpy(ln.data(), &mem[li * 64], 64);
        set_line512(ln);
        bool rv = false; uint64_t rb = 0;
        read_bndry(static_cast<uint16_t>(480 + li), 0, rv, rb);

        uint8_t off = 0;
        while (off < 64) {
          ++total_cycles;
          dut.d0_use_bp_bndry_i = 0;
          dut.d0_bndry_valid_i = rv ? 1 : 0;
          dut.d0_bndry_bits_i = rb;
          dut.d0_pc_off_i = off;
          set_d0_prev_strad(has_strad, st_b, st_len, st_need);
          dut.eval();

          // Check forward progress & byte conservation every single cycle!
          uint32_t accounted = 0;
          for (int l = 0; l < 4; ++l) {
            if ((dut.d0_out_valid_o >> l) & 1U) {
              uint8_t ilen = d0_lane_len(l);
              accounted += ilen;
              ++total_insns;
              for (int k = 0; k < ilen; ++k) reconstructed.push_back(d0_lane_byte(l, k));
            }
          }
          if (dut.d0_strad_valid_o) accounted += dut.d0_strad_len_o;

          uint32_t expected_acc = has_strad
                                      ? (static_cast<uint32_t>(st_len) + dut.d0_next_off_o)
                                      : (static_cast<uint32_t>(dut.d0_next_off_o) - off);
          if (accounted != expected_acc || dut.d0_next_off_o <= off) {
            check(false, "d0-torture: byte conservation or forward progress violated!");
            break;
          }

          if (dut.d0_repair_valid_o) {
            rb = dut.d0_repair_bndry_bits_o;
            rv = true;
            dut.bp_repair_valid_i = 1;
            dut.bp_repair_line_idx_i = static_cast<uint16_t>(480 + li);
            dut.bp_repair_bndry_bits_i = rb;
            tick();
            dut.bp_repair_valid_i = 0;
          }

          has_strad = (dut.d0_strad_valid_o != 0);
          st_len = dut.d0_strad_len_o;
          st_need = dut.d0_strad_need_o;
          for (int k = 0; k < 15; ++k) st_b[k] = d0_strad_byte(k);

          off = static_cast<uint8_t>(dut.d0_next_off_o);
        }
      }
      if (has_strad) {
        for (int k = 0; k < st_len; ++k) reconstructed.push_back(st_b[k]);
      }
      set_d0_prev_strad(false, st_b, 0, 0);
      check(reconstructed.size() == mem.size() && reconstructed == mem,
            "d0-torture: 4 KiB multi-line stream reconstructed 100% byte-exact");
      check(total_insns > 500 && total_cycles > 0, "d0-torture: exercised >500 variable-len insns");
    }
  }

  // =========================================================================
  // Suite 4: mosaic_chimera_microstate (Stack-RAT, pred_mask, defer_ctrl, ckpt)
  // =========================================================================
  void test_microstate() {
    reset_dut();

    // --- 4A: Circular Stack-RAT ---
    check(dut.ms_srat_top_o == 0 && dut.ms_srat_tag_word_o == 0xFFFFU,
          "ustate-srat: reset top=0, tag_word=0xFFFF");
    for (int i = 0; i < 8; ++i) {
      check(get_ms_reg_map(i) == i, "ustate-srat: reset identity reg_map");
    }

    // 4-wide chained bundle in 1 cycle:
    //   lane 0: PUSH (tag=0b00) -> top=7, tag[7]=00, dst_phys=7
    //   lane 1: PUSH (tag=0b01) -> top=6, tag[6]=01, dst_phys=6
    //   lane 2: SWAP(1) -> swaps ring[6] (phys 6, tag 01) <-> ring[7] (phys 7, tag 00)
    //   lane 3: SET_TAG(idx=0, tag=0b10) -> sets ring[6] tag to 10; pre-op src0=ST(0) reads phys 7, tag 00!
    dut.ms_has_delay_slot_i = 0;
    dut.ms_lane_valid_i = 0xF;
    dut.ms_advance_i = 1;
    set_ms_srat_lane(0, SRAT_PUSH, 0, 0, 0, 0);
    set_ms_srat_lane(1, SRAT_PUSH, 0, 1, 0, 0);
    set_ms_srat_lane(2, SRAT_SWAP, 1, 0, 0, 1);
    set_ms_srat_lane(3, SRAT_SET_TAG, 0, 2, 0, 1);
    // Also save checkpoint 0 at lane 1 (after 2 pushes, BEFORE swap & set_tag!)
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 0;
    dut.ms_ckpt_save_lane_en_i = 1;
    dut.ms_ckpt_save_lane_i = 1;
    dut.eval();

    check(get_ms_dst_phys(0) == 7 && get_ms_dst_phys(1) == 6, "ustate-srat: chained PUSH dst phys 7, 6");
    check(get_ms_src0_phys(2) == 6 && get_ms_src1_phys(2) == 7, "ustate-srat: lane2 pre-swap src0=6, src1=7");
    check(get_ms_src0_phys(3) == 7 && get_ms_src1_phys(3) == 6 && get_ms_src0_tag(3) == 0,
          "ustate-srat: lane3 sees post-swap ST(0)=phys 7 (tag 0), ST(1)=phys 6");
    tick();
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;

    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 7 && get_ms_reg_map(7) == 6,
          "ustate-srat: post-bundle top=6 and reg_map[6]=7, reg_map[7]=6");
    check(((dut.ms_srat_tag_word_o >> 12) & 0x3U) == 2 &&
          ((dut.ms_srat_tag_word_o >> 14) & 0x3U) == 1,
          "ustate-srat: post-bundle tag_word[6]=2, tag_word[7]=1");

    // Save whole-bundle checkpoint 1, verify NOP lane preserves state, then run POPs
    dut.ms_advance_i = 1;
    dut.ms_lane_valid_i = 0xF;
    for (int l = 0; l < 4; ++l) set_ms_srat_lane(l, SRAT_NOP, 0, 0, 0, 0);
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 1;
    tick();
    dut.ms_ckpt_save_i = 0;
    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 7 && get_ms_reg_map(7) == 6,
          "ustate-srat: SRAT_NOP bundle preserves Stack-RAT state");

    dut.ms_advance_i = 1;
    dut.ms_lane_valid_i = 0xF;
    for (int l = 0; l < 4; ++l) set_ms_srat_lane(l, SRAT_POP, 0, 0, 0, 0);
    tick();
    check(dut.ms_srat_top_o == 2, "ustate-srat: 4 POPs wrap top 6 -> 2 mod 8");

    // Restore checkpoint 0 (intra-bundle after lane 1: top=6, identity reg_map, tag[6]=1, tag[7]=0)
    dut.ms_advance_i = 0;
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 0;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 6 && get_ms_reg_map(7) == 7 &&
          ((dut.ms_srat_tag_word_o >> 12) & 0x3U) == 1 &&
          ((dut.ms_srat_tag_word_o >> 14) & 0x3U) == 0,
          "ustate-srat: O(1) intra-bundle checkpoint 0 rollback exact");

    // Restore checkpoint 1 (post-swap state!)
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 1;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 7 && get_ms_reg_map(7) == 6 &&
          ((dut.ms_srat_tag_word_o >> 12) & 0x3U) == 2,
          "ustate-srat: O(1) whole-bundle checkpoint 1 rollback exact");

    // Committed Stack-RAT update + full flush recovery
    dut.ms_srat_cmt_we_i = 1;
    dut.ms_srat_cmt_top_i = 5;
    dut.ms_srat_cmt_tag_word_i = 0xAB55U;
    dut.ms_srat_cmt_reg_map_i = 0xFAC688U;  // [0,1,2,3,4,5,6,7] packed 3b each
    tick();
    dut.ms_srat_cmt_we_i = 0;
    dut.ms_flush_i = 1;
    tick();
    dut.ms_flush_i = 0;
    check(dut.ms_srat_top_o == 5 && dut.ms_srat_tag_word_o == 0xAB55U,
          "ustate-srat: flush restores committed Stack-RAT");

    // --- 4B: Short-Window Predicate Shift Register (1..4 insns across bundles + rollback) ---
    reset_dut();
    dut.ms_has_delay_slot_i = 0;
    dut.ms_lane_valid_i = 0xF;
    dut.ms_advance_i = 1;
    // Bundle 0: lane 2 opens predicate window: cnt=4, mask=0b0000_1010 (T,E,T,E), cond=0x9
    for (int l = 0; l < 4; ++l) set_ms_pred_lane(l, false, 0, 0, 0);
    set_ms_pred_lane(2, true, 4, 0x0A, 0x9);
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 2;  // save post-bundle-0 state (cnt=3, mask=0x05, cond=0x9)
    dut.eval();
    check(dut.ms_out_pred_en_o == 0x8 && get_ms_pred_cond(3) == 0x9 &&
          ((dut.ms_out_pred_pol_o >> 3) & 1U) == 0,
          "ustate-pred: lane 2 opens window, lane 3 gets 1st pred (cond=9, pol=0)");
    tick();
    dut.ms_ckpt_save_i = 0;
    check(dut.ms_pred_cnt_o == 3 && dut.ms_pred_mask_o == 0x05 && dut.ms_pred_cond_o == 0x9,
          "ustate-pred: post-bundle0 residual state cnt=3, mask=0x05, cond=9");

    // Bundle 1: 4 normal instructions -> lanes 0,1,2 predicated (pol=1,0,1), lane 3 unpredicated!
    set_ms_pred_lane(2, false, 0, 0, 0);
    dut.eval();
    check(dut.ms_out_pred_en_o == 0x7 &&
          get_ms_pred_cond(0) == 0x9 && ((dut.ms_out_pred_pol_o >> 0) & 1U) == 1 &&
          get_ms_pred_cond(1) == 0x9 && ((dut.ms_out_pred_pol_o >> 1) & 1U) == 0 &&
          get_ms_pred_cond(2) == 0x9 && ((dut.ms_out_pred_pol_o >> 2) & 1U) == 1 &&
          get_ms_pred_cond(3) == 0x0,
          "ustate-pred: shifts cleanly across bundle boundary (lanes 0..2 pred, lane 3 clear)");
    tick();
    check(dut.ms_pred_cnt_o == 0 && dut.ms_pred_mask_o == 0 && dut.ms_pred_cond_o == 0,
          "ustate-pred: window cleanly zeroed on expiry");

    // Restore checkpoint 2 -> mid-window state restored!
    dut.ms_advance_i = 0;
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 2;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_pred_cnt_o == 3 && dut.ms_pred_mask_o == 0x05 && dut.ms_pred_cond_o == 0x9,
          "ustate-pred: O(1) checkpoint 2 rollback exact");

    // Flush clears active predicate window
    dut.ms_flush_i = 1;
    tick();
    dut.ms_flush_i = 0;
    check(dut.ms_pred_cnt_o == 0 && dut.ms_pred_mask_o == 0 && dut.ms_pred_cond_o == 0,
          "ustate-pred: flush clears predicate window");

    // --- 4C: Single-Beat Delay-Slot Reorder Controller ---
    reset_dut();
    dut.ms_has_delay_slot_i = 1;
    dut.ms_advance_i = 1;

    // Case 1: Intra-bundle single swap [B0, D1, I2, I3] -> [D1(bd, B0.pc), B0, I2, I3]
    dut.ms_lane_valid_i = 0xF;
    dut.ms_in_is_branch_i = 0x1;  // lane 0 is branch
    set_ms_pc(0, 0x1000); set_ms_payload(0, 0xB0);
    set_ms_pc(1, 0x1004); set_ms_payload(1, 0xD1);
    set_ms_pc(2, 0x1008); set_ms_payload(2, 0x12);
    set_ms_pc(3, 0x100C); set_ms_payload(3, 0x13);
    dut.eval();
    check(dut.ms_out_valid_o == 0xF && dut.ms_consumed_mask_o == 0xF &&
          get_ms_out_pc(0) == 0x1004 && get_ms_out_payload(0) == 0xD1 &&
          dut.ms_bd_slot_o == 0x1 && get_ms_bd_bpc(0) == 0x1000 &&
          get_ms_out_pc(1) == 0x1000 && get_ms_out_payload(1) == 0xB0 &&
          get_ms_out_pc(2) == 0x1008 && get_ms_out_pc(3) == 0x100C,
          "ustate-defer: intra-bundle swap [B0,D1,I2,I3] -> [D1(bd,B0.pc),B0,I2,I3]");
    tick();
    check(dut.ms_defer_valid_o == 0, "ustate-defer: no pending branch after intra-bundle swap");

    // Case 2: Double intra-bundle swap [B0, D1, B2, D3]
    dut.ms_in_is_branch_i = 0x5;  // lanes 0 & 2 are branches
    set_ms_pc(0, 0x2000); set_ms_payload(0, 0xB0);
    set_ms_pc(1, 0x2004); set_ms_payload(1, 0xD1);
    set_ms_pc(2, 0x2008); set_ms_payload(2, 0xB2);
    set_ms_pc(3, 0x200C); set_ms_payload(3, 0xD3);
    dut.eval();
    check(dut.ms_out_valid_o == 0xF && dut.ms_bd_slot_o == 0x5 &&
          get_ms_out_pc(0) == 0x2004 && get_ms_bd_bpc(0) == 0x2000 &&
          get_ms_out_pc(1) == 0x2000 &&
          get_ms_out_pc(2) == 0x200C && get_ms_bd_bpc(2) == 0x2008 &&
          get_ms_out_pc(3) == 0x2008,
          "ustate-defer: double intra-bundle swap exact");
    tick();

    // Case 3: Cross-line trailing branch [I0, I1, I2, B3] -> latches B3, save ckpt 3!
    dut.ms_in_is_branch_i = 0x8;  // lane 3 is branch
    set_ms_pc(0, 0x3000); set_ms_payload(0, 0x30);
    set_ms_pc(1, 0x3004); set_ms_payload(1, 0x31);
    set_ms_pc(2, 0x3008); set_ms_payload(2, 0x32);
    set_ms_pc(3, 0x300C); set_ms_payload(3, 0xB3);
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 3;
    dut.eval();
    check(dut.ms_out_valid_o == 0x7 && dut.ms_consumed_mask_o == 0xF && dut.ms_bd_slot_o == 0,
          "ustate-defer: trailing branch emits [I0,I1,I2] and holds B3");
    tick();
    dut.ms_ckpt_save_i = 0;
    check(dut.ms_defer_valid_o == 1 && dut.ms_defer_pc_o == 0x300C &&
          dut.ms_defer_payload_o == 0xB3,
          "ustate-defer: B3 latched in defer_ctrl_q");

    // Next bundle has 4 valid insns [D0, I1, I2, I3] -> emits [D0(bd,0x300C), B3, I1, I2], backpressures I3!
    dut.ms_in_is_branch_i = 0x0;
    set_ms_pc(0, 0x3010); set_ms_payload(0, 0xD0);
    set_ms_pc(1, 0x3014); set_ms_payload(1, 0x41);
    set_ms_pc(2, 0x3018); set_ms_payload(2, 0x42);
    set_ms_pc(3, 0x301C); set_ms_payload(3, 0x43);
    dut.eval();
    check(dut.ms_out_valid_o == 0xF && dut.ms_consumed_mask_o == 0x7 &&
          dut.ms_bd_slot_o == 0x1 && get_ms_bd_bpc(0) == 0x300C &&
          get_ms_out_pc(0) == 0x3010 && get_ms_out_payload(0) == 0xD0 &&
          get_ms_out_pc(1) == 0x300C && get_ms_out_payload(1) == 0xB3 &&
          get_ms_out_pc(2) == 0x3014 && get_ms_out_pc(3) == 0x3018,
          "ustate-defer: cross-line pair + exact 4-wide backpressure (consumed=0b0111)");
    tick();
    check(dut.ms_defer_valid_o == 0, "ustate-defer: defer cleared after cross-line pair");

    // Restore checkpoint 3 -> pending branch B3 is restored!
    dut.ms_advance_i = 0;
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 3;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_defer_valid_o == 1 && dut.ms_defer_pc_o == 0x300C &&
          dut.ms_defer_payload_o == 0xB3,
          "ustate-defer: O(1) checkpoint 3 restores pending cross-line branch");

    // Full flush clears pending branch
    dut.ms_flush_i = 1;
    tick();
    dut.ms_flush_i = 0;
    check(dut.ms_defer_valid_o == 0, "ustate-defer: flush clears pending cross-line branch");

    // has_delay_slot_i == 0 pass-through
    dut.ms_has_delay_slot_i = 0;
    dut.ms_lane_valid_i = 0xF;
    dut.ms_in_is_branch_i = 0xF;
    dut.eval();
    check(dut.ms_out_valid_o == 0xF && dut.ms_bd_slot_o == 0 &&
          get_ms_out_pc(0) == 0x3010 && get_ms_out_pc(1) == 0x3014,
          "ustate-defer: has_delay_slot_i=0 is pure pass-through");
  }
};

}  // namespace

int main(int argc, char** argv) {
  Bench bench(argc, argv);
  bench.test_hook_cam();
  bench.test_bndry_predec();
  bench.test_d0_slicer();
  bench.test_microstate();

  const char* mode_tag =
#ifdef USE_ICS55_SRAM_MACROS
      "H1_ICS55_HARD_SRAM";
#else
      "H0_BEHAV_SRAM";
#endif

  std::printf("TB_MODE=%s CHECKS=%d FAILS=%d BNDRY_TRACE_CYCLES=%llu BNDRY_TRACE_HASH=0x%016llx\n",
              mode_tag, bench.checks, bench.fails,
              static_cast<unsigned long long>(bench.bndry_trace_cycles),
              static_cast<unsigned long long>(bench.bndry_trace_hash));

  return (bench.fails == 0) ? 0 : 1;
}
