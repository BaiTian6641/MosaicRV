// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_v31_p2a_fe_blocks.cpp -- Exhaustive Unit & Red-Team Regression
// Testbench for W4 Chimera-Omni v3.1 Phase 2A Shared-Track Frontend Blocks:
//   1. mosaic_slot0_hook_cam     (16-entry priority/priv/sticky-lock/slot0-guard)
//   2. mosaic_chimera_bndry_predec (3-stage II=1 streaming, 2x 512x64 SRAM,
//                                   14-prefix, beat-order, epoch/slot repair guard)
//   3. mosaic_chimera_d0_slicer  (4-wide FF4S, 1..14B straddle, 14-prefix micro-FSM,
//                                   P0-1 mathematically sound Trap-2 repair)
//   4. mosaic_chimera_microstate (output-lane aligned Stack-RAT, pred_mask,
//                                   defer_ctrl, P0-3 illegal-BD trap, partial accept)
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

// Golden VAR_LUT length model supporting up to 14 consecutive prefix bytes + has_aux_len
GoldenLen golden_var_len(const std::vector<uint8_t>& buf, size_t pos,
                         const std::array<uint8_t, 256>& lut) {
  size_t avail = (pos < buf.size()) ? (buf.size() - pos) : 0;
  unsigned pcnt = 0;
  unsigned pext = 0;
  for (unsigned p = 0; p < 15; ++p) {
    if (p >= avail) {
      return {false, 15};
    }
    uint8_t d = lut[buf[pos + p]];
    bool is_pfx = ((d >> 5) & 1U) != 0U;
    bool has_aux = ((d >> 4) & 1U) != 0U;
    uint8_t braw = d & 0x0FU;
    if (is_pfx && p < 14) {
      pcnt += 1U;
      pext = sat15(pext + braw);
    } else {
      uint8_t base = (braw == 0U) ? 1U : braw;
      uint8_t base_aux = (base < 2U) ? 2U : base;
      if (!is_pfx && has_aux && p < 14) {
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
  return {true, 15};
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

// Check P0-1 Soundness Invariant: EVERY adjacent pair (i, j) in bbits with
// j - i <= 15 MUST satisfy golden_var_len(line, i) == {true, j - i}!
bool check_bndry_soundness(const std::array<uint8_t, 64>& line, uint64_t bbits,
                           const std::array<uint8_t, 256>& lut) {
  std::vector<uint8_t> v(line.begin(), line.end());
  int prev = -1;
  for (int b = 0; b < 64; ++b) {
    if ((bbits >> b) & 1ULL) {
      if (prev >= 0 && (b - prev) <= 15) {
        GoldenLen gl = golden_var_len(v, static_cast<size_t>(prev), lut);
        if (!gl.known || gl.len != static_cast<uint8_t>(b - prev)) {
          return false;
        }
      }
      prev = b;
    }
  }
  return true;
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
          (static_cast<uint64_t>(dut.bp_active_slot_id_o & 7U) << 3) |
          (static_cast<uint64_t>(dut.bp_active_epoch_o & 0xFFU) << 8) |
          (static_cast<uint64_t>(dut.bp_rd_epoch_o & 0xFFU) << 16) |
          (static_cast<uint64_t>(dut.bp_refill_busy_o & 1U) << 24) |
          (static_cast<uint64_t>(dut.bp_refill_commit_o & 1U) << 25);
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
    dut.bp_repair_slot_id_i = 0;
    dut.bp_repair_epoch_i = 0;
    dut.bp_repair_bndry_bits_i = 0;
    dut.bp_rd_en_i = 0;
    dut.bp_rd_line_idx_i = 0;
    dut.bp_rd_slot_id_i = 0;

    // D0 slicer
    dut.d0_req_valid_i = 0;
    dut.d0_resp_stall_i = 0;
    dut.d0_flush_i = 0;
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
    dut.ms_out_accept_cnt_i = 4;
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
  void set_hk_insn(int lane, uint32_t insn) { dut.hk_insn_i[lane] = insn; }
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

  void drive_refill_beat(uint16_t line_idx, int beat, const std::array<uint8_t, 64>& line,
                         uint8_t mode, uint8_t slot_id) {
    dut.bp_mode_i = mode;
    dut.bp_refill_valid_i = 1;
    dut.bp_refill_beat_i = beat & 3;
    dut.bp_refill_line_idx_i = line_idx;
    dut.bp_refill_slot_id_i = slot_id;
    for (int w = 0; w < 4; ++w) {
      int off = beat * 16 + w * 4;
      uint32_t v = static_cast<uint32_t>(line[off + 0]) |
                   (static_cast<uint32_t>(line[off + 1]) << 8) |
                   (static_cast<uint32_t>(line[off + 2]) << 16) |
                   (static_cast<uint32_t>(line[off + 3]) << 24);
      dut.bp_refill_data_i[w] = v;
    }
  }

  // Stream 4 beats (zero L2 bubbles) + wait for VAR_LUT 4B/cycle scan drain
  void refill_line(uint16_t line_idx, const std::array<uint8_t, 64>& line,
                   uint8_t mode, uint8_t slot_id) {
    for (int beat = 0; beat < 4; ++beat) {
      drive_refill_beat(line_idx, beat, line, mode, slot_id);
      tick();
    }
    dut.bp_refill_valid_i = 0;
    int guard = 0;
    while (dut.bp_refill_busy_o && guard < 80) {
      tick();
      ++guard;
    }
    check(guard < 80, "bndry: refill_busy_o must clear within 80 cycles");
  }

  void read_bndry(uint16_t line_idx, uint8_t slot_id, bool& out_valid,
                  uint64_t& out_bits, uint8_t* out_epoch = nullptr) {
    dut.bp_rd_en_i = 1;
    dut.bp_rd_line_idx_i = line_idx;
    dut.bp_rd_slot_id_i = slot_id;
    tick();
    dut.bp_rd_en_i = 0;
    out_valid = (dut.bp_rd_valid_o != 0);
    out_bits = dut.bp_rd_bndry_bits_o;
    if (out_epoch) *out_epoch = static_cast<uint8_t>(dut.bp_rd_epoch_o);
  }

  void write_repair(uint16_t line_idx, uint8_t slot_id, uint8_t epoch, uint64_t bits) {
    dut.bp_repair_valid_i = 1;
    dut.bp_repair_line_idx_i = line_idx;
    dut.bp_repair_slot_id_i = slot_id;
    dut.bp_repair_epoch_i = epoch;
    dut.bp_repair_bndry_bits_i = bits;
    tick();
    dut.bp_repair_valid_i = 0;
  }

  // Execute one D0 slice request (D0a -> D0b pipelined: 1 tick on fast path,
  // multi-tick micro-FSM on rare slow path). Returns number of clock ticks (>= 1).
  int run_d0_slice() {
    dut.d0_req_valid_i = 1;
    tick();
    dut.d0_req_valid_i = 0;
    int cyc = 1;
    while (!dut.d0_resp_valid_o && cyc < 64) {
      tick();
      ++cyc;
    }
    check(dut.d0_resp_valid_o != 0, "d0: micro-FSM must terminate within 64 cycles");
    return cyc;
  }

  void finish_d0_slice() {
    dut.d0_req_valid_i = 0;
    dut.eval();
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
  // Suite 1: mosaic_slot0_hook_cam (incl. P2-3 / A1.4 target_slot==0 reject)
  // =========================================================================
  void test_hook_cam() {
    reset_dut();
    check(dut.hk_cfg_locked_o == 0, "hook: unlocked after reset");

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

    // P2-3 / A1.4: target_slot == 0 MUST be rejected (no Slot-0 self-redirect!)
    write_entry(2, true, 0xFFFFFFFFU, 0x55AA1234U, 0, 0x042, true, true);
    dut.hk_priv_i = 0;
    dut.hk_insn_valid_i = 0x1;
    set_hk_insn(0, 0x55AA1234U);
    dut.eval();
    check(dut.hk_hit_o == 0, "hook-P2-3: cfg_target_slot==0 rejected (no Slot-0 self-redirect)");

    write_entry(0, true, 0xFFFFFFFFU, 0x1234500BU, 1, 0x100, true, false);
    write_entry(3, true, 0x0000007FU, 0x0000000BU, 2, 0x103, true, true);
    write_entry(4, true, 0x0000007FU, 0x0000000BU, 3, 0x104, false, true);
    write_entry(7, true, 0x0000007FU, 0x0000002BU, 1, 0x207, false, true);
    write_entry(11, true, 0x0000007FU, 0x0000005BU, 2, 0x2AB, true, false);
    write_entry(14, true, 0x0000007FU, 0x0000007BU, 3, 0x3EE, false, false);
    write_entry(15, true, 0x00000003U, 0x00000003U, 3, 0x3FF, true, true);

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

    dut.hk_priv_i = 1;
    set_hk_insn(1, 0xAAAA002BU);
    set_hk_insn(3, 0xCCCC0000U);
    dut.eval();
    check(dut.hk_hit_o == 0x7, "hook: S-mode hits lanes 0..2, misses lane 3");
    check(get_hk_idx(0) == 3 && get_hk_slot(0) == 2 && get_hk_tag(0) == 0x103, "hook: S-mode skips U-only entry 0");
    check(get_hk_idx(1) == 7 && get_hk_slot(1) == 1 && get_hk_tag(1) == 0x207, "hook: S-mode hits S-only entry 7");
    check(get_hk_idx(2) == 15 && get_hk_slot(2) == 3 && get_hk_tag(2) == 0x3FF, "hook: S-mode skips U-only entry 11");
    check(get_hk_slot(3) == 0 && get_hk_tag(3) == 0, "hook: miss zeroes outputs");

    for (int p : {2, 3}) {
      dut.hk_priv_i = p;
      dut.eval();
      check(dut.hk_hit_o == 0, "hook: fail-closed in M-mode / reserved priv");
    }

    write_entry(3, false, 0, 0, 0, 0, false, false);
    dut.hk_priv_i = 1;
    dut.eval();
    check(get_hk_idx(0) == 4 && get_hk_slot(0) == 3 && get_hk_tag(0) == 0x104,
          "hook: disabling entry 3 reveals group-1 entry 4");

    dut.hk_insn_valid_i = 0x5;
    dut.eval();
    check(dut.hk_hit_o == 0x5, "hook: insn_valid_i masks inactive lanes");

    write_entry(5, true, 0xFFFFFFFFU, 0xDEADBEEFU, 2, 0x155, true, true, true);
    check(dut.hk_cfg_locked_o == 1, "hook: sticky lock latched");

    dut.hk_priv_i = 0;
    dut.hk_insn_valid_i = 0x1;
    set_hk_insn(0, 0xDEADBEEFU);
    dut.eval();
    check((dut.hk_hit_o & 1U) == 1 && get_hk_idx(0) == 5 && get_hk_tag(0) == 0x155,
          "hook: final write concurrent with lock committed");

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
  // Suite 2: mosaic_chimera_bndry_predec (+ H0 == H1 trace + P0-2/P1-4/P2-3)
  // =========================================================================
  void load_rich_var_lut() {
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

    bool rv = false;
    uint64_t rb = 0;
    uint8_t repoch = 0;
    read_bndry(0, 0, rv, rb);
    check(!rv && rb == 0, "bndry: post-reset read line 0 invalid & zeroed");
    read_bndry(512, 0, rv, rb);
    check(!rv && rb == 0, "bndry: post-reset read line 512 (bank1) invalid & zeroed");

    // 1. FIXED32, FIXED16, FIXED32_BE across Bank 0 & Bank 1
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

    // 2. Load rich VAR_LUT and stream 32 diverse lines + 7-prefix & 14-prefix lines (P1-4!)
    load_rich_var_lut();
    XorShift64 rng;
    for (int t = 0; t < 32; ++t) {
      std::array<uint8_t, 64> vl{};
      for (int b = 0; b < 64; ++b) {
        uint64_t r = rng.next();
        uint8_t sel = static_cast<uint8_t>(r & 7U);
        if (sel == 0) vl[b] = static_cast<uint8_t>(0x10 + ((r >> 8) % 6));
        else if (sel == 1) vl[b] = static_cast<uint8_t>(0x20 + ((r >> 8) & 7));
        else if (sel == 2) vl[b] = static_cast<uint8_t>((r >> 8) & 0xF);
        else vl[b] = static_cast<uint8_t>((r >> 8) & 0xFF);
      }
      if (t == 0) {
        // Beat-crossing prefixes, 7-prefix multi-byte insn, aux crossing 47->48
        vl[14] = 0x10; vl[15] = 0x14; vl[16] = 0x20; vl[17] = 0x34;
        vl[28] = 0x10; vl[29] = 0x10; vl[30] = 0x10; vl[31] = 0x10;
        vl[32] = 0x10; vl[33] = 0x10; vl[34] = 0x10; vl[35] = 0x02;  // 7 pfx + 2B op = 9B
        vl[47] = 0x21; vl[48] = 0x35;
      } else if (t == 1) {
        // P1-4: 14 consecutive prefixes + has_aux opcode at byte 14 (MUST clamp to 15B!)
        for (int k = 0; k < 14; ++k) vl[k] = 0x10;
        vl[14] = 0x20;  // has_aux at 14th prefix -> clamped to 15B, next at 15!
        vl[15] = 0x01;
        // 14 consecutive prefixes starting at byte 16 -> 15B (16..30), next at 31
        for (int k = 0; k < 14; ++k) vl[16 + k] = 0x11;
        vl[30] = 0x12;  // 15th byte also prefix -> cap terminates at 15B!
        // 14 consecutive prefixes crossing beat 1->2 (bytes 31..44, op at 45)
        for (int k = 0; k < 14; ++k) vl[31 + k] = 0x10;
        vl[45] = 0x20;  // clamped to 15B (31..45), next at 46!
      } else if (t == 2) {
        // 14 prefixes starting at byte 2 (bytes 2..15 = 14 prefixes -> SC_PREFIX pcnt=14 -> byte 16 is 15th byte!)
        vl[0] = 0x02;
        for (int k = 2; k < 16; ++k) vl[k] = 0x10;
        vl[16] = 0x20;  // byte 16 = 15th byte (next insn MUST start at byte 17!)
        vl[17] = 0x03;
      }
      uint16_t lidx = (t < 16) ? static_cast<uint16_t>(10 + t * 17) : static_cast<uint16_t>(520 + (t - 16) * 23);
      refill_line(lidx, vl, MODE_VAR_LUT, 0);
      read_bndry(lidx, 0, rv, rb);
      uint64_t exp = golden_bndry_64(vl, MODE_VAR_LUT, sw_lut);
      check(rv && rb == exp, "bndry: VAR_LUT 3-stage II=1 (incl. 7..14 prefixes) matches golden");
    }

    // 3. Back-to-Back Zero-Bubble FIXED Refills + Consecutive VAR_LUT Refills
    {
      std::array<uint8_t, 64> la{}, lb{};
      la.fill(0x03);
      lb.fill(0x05);
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(200, beat, la, MODE_FIXED32, 0);
        tick();
      }
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(700, beat, lb, MODE_FIXED16, 0);
        tick();
      }
      dut.bp_refill_valid_i = 0;
      read_bndry(200, 0, rv, rb);
      check(rv && rb == 0x1111111111111111ULL, "bndry: back-to-back FIXED32 line A exact");
      read_bndry(700, 0, rv, rb);
      check(rv && rb == 0x5555555555555555ULL, "bndry: back-to-back FIXED16 line B exact");
    }

    // 4. Simultaneous cross-bank write + read on exact Stage-3 commit cycle!
    std::array<uint8_t, 64> b0line{};
    b0line.fill(0x03);
    uint64_t exp_b0 = golden_bndry_64(b0line, MODE_VAR_LUT, sw_lut);
    for (int beat = 0; beat < 4; ++beat) {
      drive_refill_beat(17, beat, b0line, MODE_VAR_LUT, 0);
      tick();
    }
    dut.bp_refill_valid_i = 0;
    {
      int g = 0;
      while (!dut.bp_refill_commit_o && g < 80) {
        tick();
        ++g;
      }
    }
    // Now chunk 15 is at Stage 3 commit! Issue simultaneous read on Bank 1 line 512:
    dut.bp_rd_en_i = 1;
    dut.bp_rd_line_idx_i = 512;
    dut.bp_rd_slot_id_i = 0;
    dut.eval();
    check(dut.bp_refill_commit_o == 1 && dut.bp_rd_ready_o == 1,
          "bndry: cross-bank commit+read has zero conflict");
    tick();
    dut.bp_rd_en_i = 0;
    check(dut.bp_rd_valid_o == 1 && dut.bp_rd_bndry_bits_o == 0x1111111111111111ULL,
          "bndry: cross-bank simultaneous read returned exact bank1 data");
    read_bndry(17, 0, rv, rb);
    check(rv && rb == exp_b0, "bndry: cross-bank simultaneous write committed bank0 data");

    // 5. Same-line Stage-3 commit + simultaneous read bypass
    for (int beat = 0; beat < 4; ++beat) {
      drive_refill_beat(42, beat, b0line, MODE_VAR_LUT, 0);
      tick();
    }
    dut.bp_refill_valid_i = 0;
    {
      int g = 0;
      while (!dut.bp_refill_commit_o && g < 80) {
        tick();
        ++g;
      }
    }
    dut.bp_rd_en_i = 1;
    dut.bp_rd_line_idx_i = 42;
    dut.bp_rd_slot_id_i = 0;
    dut.eval();
    check(dut.bp_refill_commit_o == 1 && dut.bp_rd_ready_o == 1,
          "bndry: same-line commit+read bypass ready");
    tick();
    dut.bp_rd_en_i = 0;
    check(dut.bp_rd_valid_o == 1 && dut.bp_rd_bndry_bits_o == exp_b0,
          "bndry: same-line write->read bypass returns exact commit data in 1 cycle");

    // 6. Same-bank different-line conflict (valid line 42 vs invalid line 99 -> P2-3 check!)
    std::array<uint8_t, 64> b0line5{};
    b0line5.fill(0x05);
    for (int beat = 0; beat < 4; ++beat) {
      drive_refill_beat(43, beat, b0line5, MODE_VAR_LUT, 0);
      tick();
    }
    dut.bp_refill_valid_i = 0;
    {
      int g = 0;
      while (!dut.bp_refill_commit_o && g < 80) {
        tick();
        ++g;
      }
    }
    // P2-3: reading INVALID line 99 in Bank 0 during Bank 0 write MUST NOT cause spurious conflict!
    dut.bp_rd_en_i = 1;
    dut.bp_rd_line_idx_i = 99;
    dut.bp_rd_slot_id_i = 0;
    dut.eval();
    check(dut.bp_rd_ready_o == 1, "bndry-P2-3: invalid line read never triggers bank conflict");
    // Now switch to VALID line 42 in same Bank 0 -> MUST assert conflict (rd_ready=0)!
    dut.bp_rd_line_idx_i = 42;
    dut.eval();
    check(dut.bp_rd_ready_o == 0, "bndry: same-bank valid diff-line signals conflict (rd_ready=0)");
    tick();
    dut.bp_rd_en_i = 0;
    check(dut.bp_rd_valid_o == 0 && dut.bp_rd_bndry_bits_o == 0,
          "bndry: conflicted read suppresses rd_valid_o cleanly");
    read_bndry(42, 0, rv, rb, &repoch);
    check(rv && rb == exp_b0, "bndry: non-conflicted re-read of line 42 still exact");

    // 7. P0-2 (A2.2a): Post-SMC Delayed Repair MUST BE REJECTED via coh_epoch!
    uint8_t epoch_before_smc = repoch;
    dut.bp_smc_inv_valid_i = 1;
    dut.bp_smc_inv_line_idx_i = 42;
    tick();
    dut.bp_smc_inv_valid_i = 0;
    check(dut.bp_active_epoch_o == static_cast<uint8_t>(epoch_before_smc + 1),
          "bndry-P0-2: SMC increments coh_epoch");
    // Attempt delayed repair using stale epoch_before_smc!
    write_repair(42, 0, epoch_before_smc, 0xCAFEBABE12345678ULL);
    read_bndry(42, 0, rv, rb);
    check(!rv && rb == 0, "bndry-P0-2/A2.2a: post-SMC stale-epoch repair REJECTED (no resurrection)");
    read_bndry(43, 0, rv, rb);
    check(rv, "bndry: 1-cycle SMC preserves untouched sibling line 43");

    // Live same-cycle SMC kills returning read response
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

    // Mid-refill SMC poison during beat 1!
    for (int beat = 0; beat < 4; ++beat) {
      drive_refill_beat(77, beat, b0line, MODE_VAR_LUT, 0);
      dut.bp_smc_inv_valid_i = (beat == 1) ? 1 : 0;
      dut.bp_smc_inv_line_idx_i = 77;
      tick();
    }
    dut.bp_refill_valid_i = 0;
    dut.bp_smc_inv_valid_i = 0;
    while (dut.bp_refill_busy_o) tick();
    read_bndry(77, 0, rv, rb);
    check(!rv, "bndry: mid-refill SMC poisons line 77 commit");

    // P1-4 (A2.2c): Skipped-beat 0->3 AND mismatched line-index refill MUST NEVER commit!
    drive_refill_beat(88, 0, b0line, MODE_VAR_LUT, 0);
    tick();
    drive_refill_beat(88, 3, b0line, MODE_VAR_LUT, 0);  // skipped beats 1 & 2!
    tick();
    dut.bp_refill_valid_i = 0;
    while (dut.bp_refill_busy_o) tick();
    read_bndry(88, 0, rv, rb);
    check(!rv, "bndry-P1-4/A2.2c: skipped-beat 0->3 refill poisoned & never commits");

    drive_refill_beat(89, 0, b0line, MODE_VAR_LUT, 0);
    tick();
    drive_refill_beat(89, 1, b0line, MODE_VAR_LUT, 0);
    tick();
    drive_refill_beat(90, 2, b0line, MODE_VAR_LUT, 0);  // mismatched line index!
    tick();
    drive_refill_beat(89, 3, b0line, MODE_VAR_LUT, 0);
    tick();
    dut.bp_refill_valid_i = 0;
    while (dut.bp_refill_busy_o) tick();
    read_bndry(89, 0, rv, rb);
    check(!rv, "bndry-P1-4: interleaved mismatched line_idx refill poisoned & never commits");

    // 8. Matching slot + epoch Repair Writeback succeeds!
    uint8_t cur_ep = static_cast<uint8_t>(dut.bp_active_epoch_o);
    write_repair(777, 0, cur_ep, 0xA5A5F0F012345678ULL);
    read_bndry(777, 0, rv, rb);
    check(rv && rb == 0xA5A5F0F012345678ULL, "bndry: matching slot+epoch repair stored & read back");

    // 9. Slot Switch + P0-2 (A2.2b) Cross-Slot Repair Rejection!
    dut.bp_slot_switch_i = 1;
    dut.bp_slot_switch_id_i = 3;
    tick();
    dut.bp_slot_switch_i = 0;
    check(dut.bp_active_slot_id_o == 3, "bndry: active slot updated to 3");
    read_bndry(777, 3, rv, rb);
    check(!rv, "bndry: slot_switch clears all 1024 valid bits in 1 cycle");

    // Attempt repair with OLD slot 0 (even with fresh epoch!) -> REJECTED!
    write_repair(777, 0, static_cast<uint8_t>(dut.bp_active_epoch_o), 0xDEADBEEFCAFEBABEULL);
    read_bndry(777, 3, rv, rb);
    check(!rv, "bndry-P0-2/A2.2b: stale-slot repair REJECTED (zero cross-slot poison)");
    // Attempt repair with NEW slot 3 but OLD epoch -> REJECTED!
    write_repair(777, 3, cur_ep, 0xDEADBEEFCAFEBABEULL);
    read_bndry(777, 3, rv, rb);
    check(!rv, "bndry-P0-2/A2.2b: stale-epoch repair after slot_switch REJECTED");

    // Stale slot 0 refill while active slot is 3 -> rejected; active slot 3 refill -> succeeds
    refill_line(100, b0line, MODE_FIXED32, 0);
    read_bndry(100, 3, rv, rb);
    check(!rv, "bndry: stale slot refill rejected");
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

    // 11. Round-2 Red-Team Regressions (R2-P0-1, R2-P0-2, R2-P1-1, R2-P2-1)
    {
      std::array<uint8_t, 64> line_2b{}, line_3b{}, line_4b{};
      line_2b.fill(0x02);  // 2B insns
      line_3b.fill(0x03);  // 3B insns
      line_4b.fill(0x04);  // 4B insns
      uint64_t exp_2b = golden_bndry_64(line_2b, MODE_VAR_LUT, sw_lut);
      uint64_t exp_3b = golden_bndry_64(line_3b, MODE_VAR_LUT, sw_lut);

      // R2-P0-1: Capacity-eviction beat-0 MUST immediately invalidate old bits & bump epoch
      refill_line(301, line_2b, MODE_VAR_LUT, 3);
      uint8_t ep_old = 0;
      read_bndry(301, 3, rv, rb, &ep_old);
      check(rv && rb == exp_2b, "bndry-R2-P0-1: setup line 301 valid");

      // Stream new line_3b onto same line 301 WITHOUT SMC; poll read every scan cycle!
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(301, beat, line_3b, MODE_VAR_LUT, 3);
        tick();
      }
      dut.bp_refill_valid_i = 0;
      check(dut.bp_active_epoch_o == static_cast<uint8_t>(ep_old + 1),
            "bndry-R2-P0-1: beat-0 capacity eviction increments coh_epoch");
      int stale_hits = 0;
      bool saw_new = false;
      for (int c = 0; c < 80; ++c) {
        dut.bp_rd_en_i = 1;
        dut.bp_rd_line_idx_i = 301;
        dut.bp_rd_slot_id_i = 3;
        tick();
        if (dut.bp_rd_valid_o) {
          if (dut.bp_rd_bndry_bits_o == exp_2b) ++stale_hits;
          if (dut.bp_rd_bndry_bits_o == exp_3b) { saw_new = true; break; }
        }
      }
      dut.bp_rd_en_i = 0;
      check(stale_hits == 0 && saw_new, "bndry-R2-P0-1: zero stale alias cycles during capacity replacement");

      // Pre-eviction D0 repair tagged with ep_old MUST be rejected after capacity replacement!
      write_repair(301, 3, ep_old, 0xAAAAAAAAAAAAAAAAULL);
      read_bndry(301, 3, rv, rb);
      check(rv && rb == exp_3b, "bndry-R2-P0-1: pre-eviction stale repair blocked by epoch bump");

      // R2-P0-2: Back-to-back VAR_LUT (line 301 then line 302 on cycles 4..7):
      // preserves line 301 scan, pulses refill_drop_o=1 on line 302 beat-0, leaves line 302 invalid!
      refill_line(302, line_4b, MODE_FIXED32, 3);
      read_bndry(302, 3, rv, rb);
      check(rv && rb == 0x1111111111111111ULL, "bndry-R2-P0-2: line 302 initially valid");
      check(dut.bp_refill_ready_o == 1, "bndry-R2-P0-2: refill_ready_o==1 when idle");

      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(301, beat, line_2b, MODE_VAR_LUT, 3);
        tick();
      }
      check(dut.bp_refill_ready_o == 0, "bndry-R2-P0-2: refill_ready_o==0 while VAR_LUT scanning");
      bool saw_drop = false;
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(302, beat, line_3b, MODE_VAR_LUT, 3);
        tick();
        if (beat == 0 && dut.bp_refill_drop_o) saw_drop = true;
      }
      dut.bp_refill_valid_i = 0;
      check(saw_drop, "bndry-R2-P0-2: refill_drop_o pulsed on overlapping VAR_LUT beat-0");
      while (dut.bp_refill_busy_o) tick();
      read_bndry(301, 3, rv, rb);
      check(rv && rb == exp_2b, "bndry-R2-P0-2: first in-flight VAR_LUT scan (line 301) committed cleanly");
      read_bndry(302, 3, rv, rb);
      check(!rv && rb == 0, "bndry-R2-P0-2: dropped line 302 invalidated cleanly (zero stale aliasing)");

      // R2-P1-1: Stale-slot beat-0 during active valid-slot scan MUST NOT disturb active scan!
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(303, beat, line_3b, MODE_VAR_LUT, 3);
        tick();
      }
      dut.bp_refill_valid_i = 0;
      for (int c = 0; c < 6; ++c) tick();
      uint8_t ep_pre_stale = static_cast<uint8_t>(dut.bp_active_epoch_o);
      drive_refill_beat(304, 0, line_4b, MODE_VAR_LUT, 1);  // STALE SLOT 1 != active 3!
      tick();
      dut.bp_refill_valid_i = 0;
      check(dut.bp_active_epoch_o == ep_pre_stale && dut.bp_refill_drop_o == 0,
            "bndry-R2-P1-1: stale-slot beat-0 completely ignored (no epoch bump, no drop)");
      while (dut.bp_refill_busy_o) tick();
      read_bndry(303, 3, rv, rb);
      check(rv && rb == exp_3b, "bndry-R2-P1-1: active valid-slot scan unaffected by stale-slot beat-0");

      // R2-P2-1: Exact same-cycle VAR_LUT byte-63 + FIXED32 beat-3 collision -> BOTH commit!
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(305, beat, line_2b, MODE_VAR_LUT, 3);
        tick();
      }
      dut.bp_refill_valid_i = 0;
      for (int c = 0; c < 58; ++c) tick();  // beats 0..3 at 0..3, wait 58 -> cycle 62..65!
      for (int beat = 0; beat < 4; ++beat) {
        drive_refill_beat(306, beat, line_4b, MODE_FIXED32, 3);
        tick();
      }
      dut.bp_refill_valid_i = 0;
      while (dut.bp_refill_busy_o) tick();
      read_bndry(305, 3, rv, rb);
      check(rv && rb == exp_2b, "bndry-R2-P2-1: stalled VAR_LUT line 305 committed on T+1");
      read_bndry(306, 3, rv, rb);
      check(rv && rb == 0x1111111111111111ULL, "bndry-R2-P2-1: colliding FIXED32 line 306 committed on T");
    }

    record_bndry_trace = false;
  }

  // =========================================================================
  // Suite 3: mosaic_chimera_d0_slicer (P0-1 Sound Repair, 14-Pfx, 105 Straddles)
  // =========================================================================
  void test_d0_slicer() {
    reset_dut();
    load_rich_var_lut();

    // 1. FIXED32 / FIXED32_BE / FIXED16 (ALL must complete in 0 extra cycles!)
    std::array<uint8_t, 64> line{};
    for (int i = 0; i < 64; ++i) line[i] = static_cast<uint8_t>(0xA0 + i);
    set_line512(line);
    dut.d0_use_bp_bndry_i = 0;
    dut.d0_bndry_valid_i = 0;
    dut.d0_bndry_bits_i = 0;
    dut.d0_prev_strad_valid_i = 0;

    dut.d0_mode_i = MODE_FIXED32;
    dut.d0_endian_swap_i = 0;
    dut.d0_pc_off_i = 0;
    int cyc = run_d0_slice();
    check(cyc == 1 && dut.d0_out_valid_o == 0xF && dut.d0_next_off_o == 16 && !dut.d0_line_done_o,
          "d0: FIXED32 II=1 4-wide slices off 0 -> next 16");
    check(d0_lane_byte(0, 0) == 0xA0 && d0_lane_byte(0, 3) == 0xA3, "d0: FIXED32 LE byte order");

    // Verify true back-to-back II=1 streaming: 4 consecutive fast-path requests in 4 cycles -> 16 insns!
    {
      int streamed_ok = 0;
      dut.d0_req_valid_i = 1;
      for (int step = 0; step < 4; ++step) {
        dut.d0_pc_off_i = static_cast<uint8_t>(step * 16);
        tick();
        if (dut.d0_resp_valid_o && !dut.d0_busy_o && dut.d0_out_valid_o == 0xF &&
            dut.d0_next_off_o == static_cast<uint8_t>((step + 1) * 16)) {
          ++streamed_ok;
        }
      }
      dut.d0_req_valid_i = 0;
      check(streamed_ok == 4, "d0: true II=1 back-to-back streaming (16 insns in 4 cycles, 0 bubbles)");
    }

    dut.d0_mode_i = MODE_FIXED32_BE;
    dut.d0_pc_off_i = 0;
    cyc = run_d0_slice();
    check(cyc == 1 && d0_lane_byte(0, 0) == 0xA3 && d0_lane_byte(0, 3) == 0xA0,
          "d0: FIXED32_BE II=1 endian swap");

    dut.d0_mode_i = MODE_FIXED16;
    dut.d0_endian_swap_i = 1;
    dut.d0_pc_off_i = 0;
    cyc = run_d0_slice();
    check(cyc == 1 && dut.d0_out_valid_o == 0xF && dut.d0_next_off_o == 8 &&
          d0_lane_byte(0, 0) == 0xA1 && d0_lane_byte(0, 1) == 0xA0,
          "d0: FIXED16 II=1 endian swap");

    // Unaligned FIXED32 straddle at pc_off=62 -> splice with next line in 1 cycle
    dut.d0_mode_i = MODE_FIXED32;
    dut.d0_endian_swap_i = 0;
    dut.d0_pc_off_i = 62;
    cyc = run_d0_slice();
    check(cyc == 1 && dut.d0_out_valid_o == 0 && dut.d0_strad_valid_o == 1 &&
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
    cyc = run_d0_slice();
    check(cyc == 1 && dut.d0_out_valid_o == 0xF && dut.d0_out_straddled_o == 0x1 &&
          d0_lane_off(0) == 62 && d0_lane_len(0) == 4 &&
          d0_lane_byte(0, 0) == line[62] && d0_lane_byte(0, 1) == line[63] &&
          d0_lane_byte(0, 2) == line2[0] && d0_lane_byte(0, 3) == line2[1] &&
          d0_lane_off(1) == 2 && dut.d0_next_off_o == 14,
          "d0: FIXED32 straddle splice into lane 0 + 3 lanes in 1 cycle");
    set_d0_prev_strad(false, st_bytes, 0, 0);

    // 2. Exhaustive ALL 105 (tail, need) VAR_LUT Cross-Line Straddles (tail=1..14, total=tail+1..15)!
    dut.d0_mode_i = MODE_VAR_LUT;
    dut.d0_endian_swap_i = 0;
    int strad_105_ok = 0;
    for (int tail = 1; tail <= 14; ++tail) {
      for (int total = tail + 1; total <= 15; ++total) {
        int need = total - tail;
        std::array<uint8_t, 64> la{}, lb{};
        la.fill(0x01);
        lb.fill(0x02);
        int start_off = 64 - tail;
        la[start_off] = static_cast<uint8_t>(total);
        for (int k = 1; k < tail; ++k) la[start_off + k] = static_cast<uint8_t>(0x70 + k);
        for (int k = 0; k < need; ++k) lb[k] = static_cast<uint8_t>(0x80 + k);

        uint64_t rba = golden_bndry_64(la, MODE_VAR_LUT, sw_lut);
        uint64_t rbb = golden_bndry_64(lb, MODE_VAR_LUT, sw_lut);
        set_line512(la);
        dut.d0_bndry_valid_i = 1;
        dut.d0_bndry_bits_i = rba;
        dut.d0_pc_off_i = static_cast<uint8_t>(start_off);
        run_d0_slice();
        bool ok = (dut.d0_out_valid_o == 0 && dut.d0_strad_valid_o == 1 &&
                   dut.d0_strad_len_o == tail && dut.d0_strad_need_o == need &&
                   dut.d0_next_off_o == 64 && dut.d0_line_done_o == 1);
        for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
        finish_d0_slice();

        set_line512(lb);
        dut.d0_bndry_valid_i = 1;
        dut.d0_bndry_bits_i = rbb;
        set_d0_prev_strad(true, st_bytes, static_cast<uint8_t>(tail), static_cast<uint8_t>(need));
        dut.d0_pc_off_i = 0;
        cyc = run_d0_slice();
        if (cyc != 1 || (dut.d0_out_valid_o & 1U) != 1 || dut.d0_out_straddled_o != 1 ||
            d0_lane_off(0) != start_off || d0_lane_len(0) != total) {
          ok = false;
        }
        for (int k = 0; k < tail; ++k) {
          if (d0_lane_byte(0, k) != la[start_off + k]) ok = false;
        }
        for (int k = 0; k < need; ++k) {
          if (d0_lane_byte(0, tail + k) != lb[k]) ok = false;
        }
        finish_d0_slice();
        set_d0_prev_strad(false, st_bytes, 0, 0);
        if (ok) ++strad_105_ok;
      }
    }
    check(strad_105_ok == 105, "d0-A3.3: all 105 (tail,need) VAR_LUT straddle pairs 100% exact");

    // 3. Unknown-Need Prefix (incl. 14-prefix!) & Aux Cross-Line Straddles
    {
      std::array<uint8_t, 64> la{}, lb{};
      la.fill(0x01);
      lb.fill(0x02);
      // 14 consecutive prefixes at tail of line A (bytes 50..63), opcode at lb[0] -> 15B insn!
      for (int k = 50; k < 64; ++k) la[k] = 0x10;
      lb[0] = 0x20;  // has_aux at 15th byte -> clamped to 15B (need=1!)
      set_line512(la);
      dut.d0_bndry_valid_i = 1;
      dut.d0_bndry_bits_i = golden_bndry_64(la, MODE_VAR_LUT, sw_lut);
      dut.d0_pc_off_i = 50;
      run_d0_slice();
      check(dut.d0_strad_valid_o == 1 && dut.d0_strad_len_o == 14 && dut.d0_strad_need_o == 0,
            "d0-P1-4: 14-prefix tail emits unknown-need straddle (len=14, need=0)");
      for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
      finish_d0_slice();

      set_line512(lb);
      dut.d0_bndry_valid_i = 0;
      dut.d0_bndry_bits_i = 0;
      set_d0_prev_strad(true, st_bytes, 14, 0);
      dut.d0_pc_off_i = 0;
      run_d0_slice();
      check(dut.d0_out_valid_o == 0x1 && d0_lane_len(0) == 15 && dut.d0_next_off_o == 1 &&
            d0_lane_byte(0, 0) == 0x10 && d0_lane_byte(0, 13) == 0x10 && d0_lane_byte(0, 14) == 0x20,
            "d0-P1-4: 14-prefix cross-line straddle resolves to exact 15B insn");
      finish_d0_slice();
      set_d0_prev_strad(false, st_bytes, 0, 0);

      // Aux-byte straddle: la[63]=0x20, lb[0]=0x33 -> 5B insn
      la.fill(0x01);
      la[63] = 0x20;
      lb[0] = 0x33; lb[1] = 0xE1; lb[2] = 0xE2; lb[3] = 0xE3;
      set_line512(la);
      dut.d0_bndry_valid_i = 1;
      dut.d0_bndry_bits_i = golden_bndry_64(la, MODE_VAR_LUT, sw_lut);
      dut.d0_pc_off_i = 63;
      run_d0_slice();
      check(dut.d0_strad_valid_o == 1 && dut.d0_strad_len_o == 1 && dut.d0_strad_need_o == 0,
            "d0: aux-byte straddle emits need=0");
      for (int k = 0; k < 15; ++k) st_bytes[k] = d0_strad_byte(k);
      finish_d0_slice();

      set_line512(lb);
      set_d0_prev_strad(true, st_bytes, 1, 0);
      dut.d0_pc_off_i = 0;
      run_d0_slice();
      check(dut.d0_out_valid_o == 0x1 && d0_lane_len(0) == 5 && dut.d0_next_off_o == 4 &&
            d0_lane_byte(0, 0) == 0x20 && d0_lane_byte(0, 4) == 0xE3,
            "d0: aux-byte unknown-need straddle exact");
      finish_d0_slice();
      set_d0_prev_strad(false, st_bytes, 0, 0);
    }

    // 4. P0-1 Exhaustive Soundness Sweep Across ALL pc_off=0..63 on Adversarial Lines (A3.1a/b/c & A3.2)!
    {
      XorShift64 rng;
      int total_repairs = 0;
      int unsound_repairs = 0;

      // Test 8 diverse adversarial lines (incl. Red-Team's exact A3.1a [0..1(2B), 2..4(3B), jump->3] & A3.1b gap!)
      for (int tc = 0; tc < 8; ++tc) {
        std::array<uint8_t, 64> adv{};
        if (tc == 0) {
          // A3.1a exact reproducer: 0:2B, 2:3B, 5:4B, ...
          adv.fill(0x03);
          adv[0] = 0x02; adv[2] = 0x03; adv[3] = 0x02; adv[5] = 0x04;
        } else if (tc == 1) {
          // A3.1b gap reproducer + 7-prefix multi-byte NOPs!
          adv.fill(0x04);
          adv[0] = 0x02; adv[2] = 0x03; adv[6] = 0x02;
          for (int k = 16; k < 23; ++k) adv[k] = 0x10;
          adv[23] = 0x03;  // 7 pfx + 3B = 10B
        } else {
          for (int b = 0; b < 64; ++b) {
            uint64_t r = rng.next();
            uint8_t sel = static_cast<uint8_t>(r & 7U);
            if (sel == 0) adv[b] = static_cast<uint8_t>(0x10 + ((r >> 8) % 6));
            else if (sel == 1) adv[b] = static_cast<uint8_t>(0x20 + ((r >> 8) & 7));
            else adv[b] = static_cast<uint8_t>(1 + ((r >> 8) % 12));
          }
        }
        uint64_t orig_bb = golden_bndry_64(adv, MODE_VAR_LUT, sw_lut);
        set_line512(adv);

        for (int off = 0; off < 64; ++off) {
          dut.d0_bndry_valid_i = 1;
          dut.d0_bndry_bits_i = orig_bb;
          dut.d0_pc_off_i = static_cast<uint8_t>(off);
          run_d0_slice();
          if (dut.d0_repair_valid_o) {
            ++total_repairs;
            uint64_t rep = dut.d0_repair_bndry_bits_o;
            if (!check_bndry_soundness(adv, rep, sw_lut)) {
              ++unsound_repairs;
            }
          }
          finish_d0_slice();
        }
      }
      check(total_repairs > 100 && unsound_repairs == 0,
            "d0-P0-1/A3.2: 0 unsound repairs across all pc_off=0..63 on 8 adversarial lines");
    }

    // 5. Trap-2 Repair -> Subsequent Hit Runs at 0-Bubble 4-Wide FFS Speed!
    {
      std::array<uint8_t, 64> ov{};
      ov.fill(0x01);
      for (int p = 0; p < 60; p += 5) ov[p] = 0x05;
      ov[2] = 0x02; ov[4] = 0x03; ov[7] = 0x02; ov[9] = 0x03; ov[12] = 0x03;

      refill_line(300, ov, MODE_VAR_LUT, 0);
      bool rv = false; uint64_t rb = 0; uint8_t ep = 0;
      read_bndry(300, 0, rv, rb, &ep);
      set_line512(ov);

      dut.d0_bndry_valid_i = 1; dut.d0_bndry_bits_i = rb; dut.d0_pc_off_i = 2;
      run_d0_slice();
      check(dut.d0_out_valid_o == 0x3 && d0_lane_off(0) == 2 && d0_lane_len(0) == 2 &&
            d0_lane_off(1) == 4 && d0_lane_len(1) == 3 && dut.d0_next_off_o == 7 &&
            dut.d0_repair_valid_o == 1,
            "d0-trap2: overlapping jump off=2 -> 2-wide fallback + sound repair");
      uint64_t rep1 = dut.d0_repair_bndry_bits_o;
      check(check_bndry_soundness(ov, rep1, sw_lut), "d0-trap2: rep1 sound");
      finish_d0_slice();
      write_repair(300, 0, ep, rep1);
      read_bndry(300, 0, rv, rb, &ep);

      dut.d0_bndry_valid_i = 1; dut.d0_bndry_bits_i = rb; dut.d0_pc_off_i = 7;
      run_d0_slice();
      uint64_t rep2 = dut.d0_repair_bndry_bits_o;
      check(dut.d0_repair_valid_o == 1 && check_bndry_soundness(ov, rep2, sw_lut),
            "d0-trap2: rep2 sound");
      finish_d0_slice();
      write_repair(300, 0, ep, rep2);
      read_bndry(300, 0, rv, rb, &ep);

      // Subsequent hit at off=2 MUST execute at II=1 FULL 4-wide FFS speed (1 cycle, 0 repair)!
      dut.d0_bndry_valid_i = 1; dut.d0_bndry_bits_i = rb; dut.d0_pc_off_i = 2;
      cyc = run_d0_slice();
      check(cyc == 1 && dut.d0_out_valid_o == 0xF && dut.d0_repair_valid_o == 0 &&
            d0_lane_off(0) == 2 && d0_lane_len(0) == 2 &&
            d0_lane_off(1) == 4 && d0_lane_len(1) == 3 &&
            d0_lane_off(2) == 7 && d0_lane_len(2) == 2 &&
            d0_lane_off(3) == 9 && d0_lane_len(3) == 3 &&
            dut.d0_next_off_o == 12,
            "d0-trap2: subsequent hit off=2 runs II=1 FULL 4-wide FFS (0 repair)");
      finish_d0_slice();
    }

    // 6. Randomized 4 KiB Multi-Line Byte-Stream Conservation Torture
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

      for (int li = 0; li < NLINES; ++li) {
        std::array<uint8_t, 64> ln{};
        std::memcpy(ln.data(), &mem[li * 64], 64);
        refill_line(static_cast<uint16_t>(480 + li), ln, MODE_VAR_LUT, 0);
      }

      std::vector<uint8_t> reconstructed;
      reconstructed.reserve(mem.size());
      bool has_strad = false;
      std::array<uint8_t, 15> st_b{};
      uint8_t st_len = 0, st_need = 0;
      uint32_t total_insns = 0;

      for (int li = 0; li < NLINES; ++li) {
        std::array<uint8_t, 64> ln{};
        std::memcpy(ln.data(), &mem[li * 64], 64);
        set_line512(ln);
        bool rv = false; uint64_t rb = 0; uint8_t ep = 0;
        read_bndry(static_cast<uint16_t>(480 + li), 0, rv, rb, &ep);

        uint8_t off = 0;
        while (off < 64) {
          dut.d0_use_bp_bndry_i = 0;
          dut.d0_bndry_valid_i = rv ? 1 : 0;
          dut.d0_bndry_bits_i = rb;
          dut.d0_pc_off_i = off;
          set_d0_prev_strad(has_strad, st_b, st_len, st_need);
          run_d0_slice();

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
            finish_d0_slice();
            break;
          }

          bool rep_v = (dut.d0_repair_valid_o != 0);
          uint64_t rep_bits = dut.d0_repair_bndry_bits_o;
          has_strad = (dut.d0_strad_valid_o != 0);
          st_len = dut.d0_strad_len_o;
          st_need = dut.d0_strad_need_o;
          for (int k = 0; k < 15; ++k) st_b[k] = d0_strad_byte(k);
          uint8_t nxt = static_cast<uint8_t>(dut.d0_next_off_o);
          finish_d0_slice();

          if (rep_v) {
            rb = rep_bits;
            rv = true;
            write_repair(static_cast<uint16_t>(480 + li), 0, ep, rb);
          }
          off = nxt;
        }
      }
      if (has_strad) {
        for (int k = 0; k < st_len; ++k) reconstructed.push_back(st_b[k]);
      }
      set_d0_prev_strad(false, st_b, 0, 0);
      check(reconstructed.size() == mem.size() && reconstructed == mem,
            "d0-torture: 4 KiB multi-line stream reconstructed 100% byte-exact");
      check(total_insns > 500, "d0-torture: exercised >500 variable-len insns");
    }

    // 7. R2-P2-2: Downstream `resp_ready_i == 0` Backpressure (`d0_resp_stall_i == 1`)
    {
      std::array<uint8_t, 64> bp_ln{}, junk_ln{};
      for (int i = 0; i < 64; ++i) {
        bp_ln[i] = static_cast<uint8_t>((i % 2 == 0) ? 0x02 : (0xB0 + (i & 0xF)));
        junk_ln[i] = 0xEE;
      }
      set_line512(bp_ln);
      dut.d0_use_bp_bndry_i = 0;
      dut.d0_mode_i = MODE_VAR_LUT;
      dut.d0_endian_swap_i = 0;
      dut.d0_bndry_valid_i = 0;  // Force Trap-2 repair!
      dut.d0_bndry_bits_i = 0;
      dut.d0_pc_off_i = 0;
      dut.d0_prev_strad_valid_i = 0;
      dut.d0_resp_stall_i = 0;
      run_d0_slice();

      // Capture outputs, assert backpressure (`d0_resp_stall_i = 1`), and overwrite inputs!
      uint8_t exp_v = dut.d0_out_valid_o;
      uint8_t exp_nxt = dut.d0_next_off_o;
      uint8_t exp_rep_v = dut.d0_repair_valid_o;
      uint64_t exp_rep_b = dut.d0_repair_bndry_bits_o;
      uint8_t exp_b0 = d0_lane_byte(0, 0);
      uint8_t exp_b1 = d0_lane_byte(0, 1);
      check(exp_v == 0x3 && exp_rep_v == 1 && exp_b0 == 0x02 && exp_b1 == 0xB1,
            "d0-R2-P2-2: Trap-2 repair ready before backpressure");

      dut.d0_resp_stall_i = 1;
      dut.d0_req_valid_i = 1;
      dut.d0_pc_off_i = 20;
      set_line512(junk_ln);
      dut.eval();
      check(dut.d0_busy_o == 1, "d0-R2-P2-2: busy_o asserts while resp_ready_i==0");
      bool stable = true;
      for (int c = 0; c < 5; ++c) {
        tick();
        if (!dut.d0_resp_valid_o || !dut.d0_busy_o ||
            dut.d0_out_valid_o != exp_v || dut.d0_next_off_o != exp_nxt ||
            dut.d0_repair_valid_o != exp_rep_v || dut.d0_repair_bndry_bits_o != exp_rep_b ||
            d0_lane_byte(0, 0) != exp_b0 || d0_lane_byte(0, 1) != exp_b1) {
          stable = false;
        }
      }
      check(stable, "d0-R2-P2-2: Stage D0b outputs & repair stay 100% bit-exact across 5 stalled cycles");

      // Release backpressure with new fast-path request simultaneously (zero-bubble II=1 resume!)
      dut.d0_resp_stall_i = 0;
      dut.d0_mode_i = MODE_FIXED32;
      dut.d0_req_valid_i = 1;
      dut.d0_pc_off_i = 0;
      set_line512(junk_ln);
      tick();
      dut.d0_req_valid_i = 0;
      check(dut.d0_resp_valid_o == 1 && dut.d0_out_valid_o == 0xF && dut.d0_next_off_o == 16 &&
            d0_lane_byte(0, 0) == 0xEE,
            "d0-R2-P2-2: releasing resp_ready_i accepts new fast-path request with zero bubble");
    }
  }

  // =========================================================================
  // Suite 4: mosaic_chimera_microstate (2-Stage II=1 Pipeline: S1 Delay-Slot
  //          -> S2 Stack-RAT/Pred/Ckpt; P0-3, P0-4, P1-3, P2-2 + All Regressions)
  // =========================================================================
  void test_microstate() {
    reset_dut();

    // --- 4A: Circular Stack-RAT + P1-3 (advance_i==0 ckpt guard A4.1b) ---
    check(dut.ms_srat_top_o == 0 && dut.ms_srat_tag_word_o == 0xFFFFU,
          "ustate-srat: reset top=0, tag_word=0xFFFF");

    // Cycle T0 (Stage 1): feed [PUSH(tag=0), PUSH(tag=1), SWAP(1), SET_TAG(0,2)]
    dut.ms_has_delay_slot_i = 0;
    dut.ms_out_accept_cnt_i = 4;
    dut.ms_lane_valid_i = 0xF;
    dut.ms_advance_i = 1;
    set_ms_srat_lane(0, SRAT_PUSH, 0, 0, 0, 0);
    set_ms_srat_lane(1, SRAT_PUSH, 0, 1, 0, 0);
    set_ms_srat_lane(2, SRAT_SWAP, 1, 0, 0, 1);
    set_ms_srat_lane(3, SRAT_SET_TAG, 0, 2, 0, 1);
    tick();  // Bundle A enters Stage 2!

    // Cycle T1 (Stage 2 evaluates Bundle A, Stage 1 simultaneously accepts 4 POPs at II=1!)
    for (int l = 0; l < 4; ++l) set_ms_srat_lane(l, SRAT_POP, 0, 0, 0, 0);
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 0;
    dut.ms_ckpt_save_lane_en_i = 1;
    dut.ms_ckpt_save_lane_i = 1;
    dut.eval();
    check(dut.ms_out_valid_o == 0xF &&
          get_ms_dst_phys(0) == 7 && get_ms_dst_phys(1) == 6 &&
          get_ms_src0_phys(2) == 6 && get_ms_src1_phys(2) == 7 &&
          get_ms_src0_phys(3) == 7 && get_ms_src1_phys(3) == 6 && get_ms_src0_tag(3) == 0,
          "ustate-srat: 4-wide Stage-2 permutation + tag lookup exact");
    tick();  // Bundle A commits into top_q/reg_map_q & ckpt[0]; 4 POPs enter Stage 2!
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;
    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 7 && get_ms_reg_map(7) == 6,
          "ustate-srat: post-bundle top=6 and reg_map[6]=7, reg_map[7]=6");

    // P1-3 / A4.1b: advance_i==0 + ckpt_save_lane_en_i==1 while 4 POPs sit in Stage 2
    // MUST snapshot committed pre-Stage-2 *_q (top=6), NOT speculative POPs (top=2)!
    dut.ms_advance_i = 0;
    dut.ms_lane_valid_i = 0x0;
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 1;
    dut.ms_ckpt_save_lane_en_i = 1;
    dut.ms_ckpt_save_lane_i = 3;
    tick();
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;
    // Now advance Stage 2 to commit the 4 POPs (top 6 -> 2)
    dut.ms_advance_i = 1;
    tick();
    check(dut.ms_srat_top_o == 2, "ustate-srat: 4 POPs wrap top 6 -> 2");
    // Restore ckpt 1 -> MUST be top=6 (committed *_q when advance_i was 0), NOT top=2!
    dut.ms_advance_i = 0;
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 1;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 7 && get_ms_reg_map(7) == 6,
          "ustate-P1-3/A4.1b: ckpt save during advance_i==0 snapshots committed *_q (no spec leak)");

    // Restore ckpt 0 -> intra-bundle post-lane-1 state
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 0;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_srat_top_o == 6 && get_ms_reg_map(6) == 6 && get_ms_reg_map(7) == 7,
          "ustate-srat: O(1) intra-bundle checkpoint 0 rollback exact");

    // --- 4B: Predicate Shift Register + P2-2 Zero-Residue (A4.2) + II=1 Streaming ---
    reset_dut();
    dut.ms_has_delay_slot_i = 0;
    dut.ms_out_accept_cnt_i = 4;
    dut.ms_lane_valid_i = 0xF;
    dut.ms_advance_i = 1;
    // P2-2 / A4.2: Load cnt=2 with upper garbage bits 0xFF!
    set_ms_pred_lane(0, true, 2, 0xFF, 0xB);
    tick();  // Enters Stage 2
    dut.ms_lane_valid_i = 0x0;
    set_ms_pred_lane(0, false, 0, 0, 0);
    dut.eval();
    check(dut.ms_out_pred_en_o == 0x6 && get_ms_pred_cond(1) == 0xB &&
          get_ms_pred_cond(2) == 0xB && get_ms_pred_cond(3) == 0x0,
          "ustate-pred-P2-2: cnt=2 predicates lanes 1..2 only");
    tick();  // Commits Stage 2
    check(dut.ms_pred_cnt_o == 0 && dut.ms_pred_mask_o == 0 && dut.ms_pred_cond_o == 0,
          "ustate-pred-P2-2/A4.2: upper mask bits strictly cleared (pred_mask==0 when pred_cnt==0)");

    // True II=1 back-to-back 4-wide streaming (4 consecutive bundles -> 16 insns in 4 ticks!)
    {
      int ii1_ok = 0;
      dut.ms_advance_i = 1;
      dut.ms_has_delay_slot_i = 0;
      dut.ms_lane_valid_i = 0xF;
      for (int l = 0; l < 4; ++l) set_ms_srat_lane(l, SRAT_PUSH, 0, static_cast<uint8_t>(l & 3), 0, 0);
      for (int b = 0; b < 4; ++b) {
        for (int l = 0; l < 4; ++l) set_ms_pc(l, 0x9000ULL + b * 16 + l * 4);
        tick();
        if (dut.ms_out_valid_o == 0xF && get_ms_out_pc(0) == 0x9000ULL + b * 16) ++ii1_ok;
      }
      dut.ms_lane_valid_i = 0;
      tick();  // Drain final Stage-2 bundle
      check(ii1_ok == 4 && dut.ms_srat_top_o == 0,
            "ustate-II1: 4 back-to-back 4-wide bundles (16 PUSHes -> top wraps 0->0, 0 bubbles)");
    }

    // --- 4C: P0-3 Illegal Branch-in-Delay-Slot (A4.3a) ---
    reset_dut();
    dut.ms_has_delay_slot_i = 1;
    dut.ms_out_accept_cnt_i = 4;
    dut.ms_advance_i = 1;
    // Intra-bundle [B1, B2, D2, I3]
    dut.ms_lane_valid_i = 0xF;
    dut.ms_in_is_branch_i = 0x3;  // lanes 0 & 1 are BOTH branches!
    set_ms_pc(0, 0x1000); set_ms_payload(0, 0xB1);
    set_ms_pc(1, 0x1004); set_ms_payload(1, 0xB2);
    set_ms_pc(2, 0x1008); set_ms_payload(2, 0xD2);
    set_ms_pc(3, 0x100C); set_ms_payload(3, 0x13);
    dut.eval();
    check(dut.ms_consumed_mask_o == 0x3, "ustate-P0-3/A4.3a: Stage 1 consumes only {B1,B2}");
    tick();  // Enters Stage 2; defer_valid_q cleared immediately at Stage 1
    check(dut.ms_out_valid_o == 0x3 && dut.ms_out_bd_illegal_slot_o == 0x3 &&
          get_ms_out_pc(0) == 0x1000 && get_ms_out_payload(0) == 0xB1 && dut.ms_bd_slot_o == 0x2 &&
          get_ms_out_pc(1) == 0x1004 && get_ms_out_payload(1) == 0xB2 && get_ms_bd_bpc(1) == 0x1000 &&
          dut.ms_defer_valid_o == 0,
          "ustate-P0-3/A4.3a: back-to-back [B1,B2,D2] emits {B1,B2} illegal trap in program order & halts");

    // --- 4D: P0-4 Output-Lane Aligned Checkpoints (A4.3b1 & A4.3b2) & Pred/SRAT Reorder (A4.3c) ---
    reset_dut();
    dut.ms_has_delay_slot_i = 1;
    dut.ms_out_accept_cnt_i = 4;
    dut.ms_advance_i = 1;
    // Load pred window cnt=2, mask=0b10 (slot 0 pol=0, slot 1 pol=1), cond=0x7
    dut.ms_lane_valid_i = 0x1;
    dut.ms_in_is_branch_i = 0x0;
    set_ms_pred_lane(0, true, 2, 0x02, 0x7);
    tick();  // Pred loader enters Stage 2
    // Simultaneously feed Bundle [B0 (PUSH tag=1), D1 (PUSH tag=2), I2 (POP), I3 (NOP)] into Stage 1!
    // Reordered output in Stage 2: out[0]=D1 (bd=1, pred pol=0, PUSH tag=2), out[1]=B0 (bd=0, pred pol=1, PUSH tag=1),
    //                              out[2]=I2 (POP), out[3]=I3 (NOP)
    set_ms_pred_lane(0, false, 0, 0, 0);
    dut.ms_lane_valid_i = 0xF;
    dut.ms_in_is_branch_i = 0x1;
    set_ms_pc(0, 0x4000); set_ms_payload(0, 0xB0); set_ms_srat_lane(0, SRAT_PUSH, 0, 1, 0, 0);
    set_ms_pc(1, 0x4004); set_ms_payload(1, 0xD1); set_ms_srat_lane(1, SRAT_PUSH, 0, 2, 0, 0);
    set_ms_pc(2, 0x4008); set_ms_payload(2, 0x42); set_ms_srat_lane(2, SRAT_POP,  0, 0, 0, 0);
    set_ms_pc(3, 0x400C); set_ms_payload(3, 0x43); set_ms_srat_lane(3, SRAT_NOP,  0, 0, 0, 0);
    tick();  // Pred loader commits into pred_*_q; {D1, B0, I2, I3} enters Stage 2!

    // Stage 2 evaluates {D1, B0, I2, I3}; save ckpt[0] at B0's OUTPUT lane (lane 1)!
    dut.ms_lane_valid_i = 0x0;
    dut.ms_in_is_branch_i = 0x0;
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 0;
    dut.ms_ckpt_save_lane_en_i = 1;
    dut.ms_ckpt_save_lane_i = 1;  // B0's output lane!
    dut.eval();
    // P0-4 / A4.3c: out[0]=D1 gets pred pol=0 & top 0->7 (dst=7); out[1]=B0 gets pred pol=1 & top 7->6 (dst=6)!
    check(dut.ms_out_valid_o == 0xF && dut.ms_out_pred_en_o == 0x3 &&
          get_ms_pred_cond(0) == 0x7 && ((dut.ms_out_pred_pol_o >> 0) & 1U) == 0 &&
          get_ms_pred_cond(1) == 0x7 && ((dut.ms_out_pred_pol_o >> 1) & 1U) == 1 &&
          get_ms_dst_phys(0) == 7 && get_ms_dst_phys(1) == 6 &&
          dut.ms_bd_slot_o == 0x1 && get_ms_bd_bpc(0) == 0x4000,
          "ustate-P0-4/A4.3c: pred_mask & Stack-RAT aligned to reordered output stream {D1, B0}");
    tick();  // Commits {D1, B0, I2, I3} & saves ckpt[0]!
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;
    // Live top after I2's POP is 7; restore ckpt 0 (at B0 output lane 1) -> top=6, defer_valid=0!
    check(dut.ms_srat_top_o == 7, "ustate-P0-4: post-bundle top=7 after I2 POP");
    dut.ms_advance_i = 0;
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 0;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_defer_valid_o == 0 && dut.ms_srat_top_o == 6 &&
          ((dut.ms_srat_tag_word_o >> 14) & 3U) == 2 &&  // ring[7] = D1's tag 2!
          ((dut.ms_srat_tag_word_o >> 12) & 3U) == 1,    // ring[6] = B0's tag 1!
          "ustate-P0-4/A4.3b1: B0 output-lane ckpt restores defer_valid=0 & exact {D1,B0} Stack-RAT");

    // P0-4 / A4.3b2: Cross-line B_prev in defer_q + [D_prev, I1 (PUSH), B2], ckpt at B_prev output lane 1!
    reset_dut();
    dut.ms_has_delay_slot_i = 1;
    dut.ms_out_accept_cnt_i = 4;
    dut.ms_advance_i = 1;
    dut.ms_lane_valid_i = 0x1;
    dut.ms_in_is_branch_i = 0x1;
    set_ms_pc(0, 0x5000); set_ms_payload(0, 0xB9); set_ms_srat_lane(0, SRAT_PUSH, 0, 1, 0, 0);
    tick();  // Stage 1 defers B_prev; s1_valid_q=0
    check(dut.ms_defer_valid_o == 1 && dut.ms_srat_top_o == 0,
          "ustate-P0-4: cross-line B_prev deferred before executing its SRAT op");

    // Next bundle into Stage 1: [D_prev (NOP), I1 (PUSH), B2 (branch)] -> s1=[D_prev, B_prev, I1], B2 deferred!
    dut.ms_lane_valid_i = 0x7;
    dut.ms_in_is_branch_i = 0x4;  // lane 2 = B2
    set_ms_pc(0, 0x5004); set_ms_payload(0, 0xD9); set_ms_srat_lane(0, SRAT_NOP,  0, 0, 0, 0);
    set_ms_pc(1, 0x5008); set_ms_payload(1, 0x51); set_ms_srat_lane(1, SRAT_PUSH, 0, 2, 0, 0);
    set_ms_pc(2, 0x500C); set_ms_payload(2, 0xB2); set_ms_srat_lane(2, SRAT_NOP,  0, 0, 0, 0);
    tick();  // Stage 1 captures [D_prev, B_prev, I1] into s1 & defers B2!

    // Stage 2 evaluates [D_prev, B_prev, I1]; save ckpt[2] at B_prev output lane 1!
    dut.ms_lane_valid_i = 0x0;
    dut.ms_in_is_branch_i = 0x0;
    dut.ms_ckpt_save_i = 1;
    dut.ms_ckpt_save_id_i = 2;
    dut.ms_ckpt_save_lane_en_i = 1;
    dut.ms_ckpt_save_lane_i = 1;  // B_prev output lane 1!
    tick();  // Stage 2 commits [D_prev, B_prev, I1] & saves ckpt[2]
    dut.ms_ckpt_save_i = 0;
    dut.ms_ckpt_save_lane_en_i = 0;
    check(dut.ms_defer_valid_o == 1 && dut.ms_defer_pc_o == 0x500C && dut.ms_srat_top_o == 6,
          "ustate-P0-4: live state has B2 deferred and top=6 (B_prev + I1)");
    // Restore ckpt 2 -> MUST have defer_valid=0 (NO B2!) and top=7 (B_prev only, NO I1!)
    dut.ms_advance_i = 0;
    dut.ms_ckpt_restore_i = 1;
    dut.ms_ckpt_restore_id_i = 2;
    tick();
    dut.ms_ckpt_restore_i = 0;
    check(dut.ms_defer_valid_o == 0 && dut.ms_srat_top_o == 7,
          "ustate-P0-4/A4.3b2: cross-line B_prev ckpt has defer_valid=0 & zero younger I1/B2 leak");

    // --- 4E: P1-3 Partial Output Backpressure (`out_accept_cnt_i = 1` splits `{D1, B0}`) ---
    reset_dut();
    dut.ms_has_delay_slot_i = 1;
    dut.ms_advance_i = 1;
    dut.ms_out_accept_cnt_i = 1;  // Accept ONLY out[0] = D1!
    dut.ms_lane_valid_i = 0xF;
    dut.ms_in_is_branch_i = 0x1;
    set_ms_pc(0, 0x6000); set_ms_payload(0, 0xB0); set_ms_srat_lane(0, SRAT_PUSH, 0, 1, 0, 0);
    set_ms_pc(1, 0x6004); set_ms_payload(1, 0xD1); set_ms_srat_lane(1, SRAT_PUSH, 0, 2, 0, 0);
    set_ms_pc(2, 0x6008); set_ms_payload(2, 0x62); set_ms_srat_lane(2, SRAT_NOP,  0, 0, 0, 0);
    set_ms_pc(3, 0x600C); set_ms_payload(3, 0x63); set_ms_srat_lane(3, SRAT_NOP,  0, 0, 0, 0);
    dut.eval();
    check(dut.ms_consumed_mask_o == 0x3,
          "ustate-P1-3: out_accept_cnt=1 on [B0,D1,I2,I3] consumes {B0,D1} only");
    tick();  // Stage 1 accepts ONLY D1 into s1 & holds B0 with defer_bd_done=1!
    check(dut.ms_out_valid_o == 0x1 && get_ms_out_pc(0) == 0x6004 &&
          dut.ms_bd_slot_o == 0x1 && get_ms_bd_bpc(0) == 0x6000 &&
          dut.ms_defer_valid_o == 1 && dut.ms_defer_bd_done_o == 1 &&
          dut.ms_defer_pc_o == 0x6000,
          "ustate-P1-3: Stage 2 emits D1 while Stage 1 holds B0 with defer_bd_done=1");

    // Next cycle: feed remaining [I2, I3] with out_accept_cnt=4 -> Stage 1 drains [B0(bd=0), I2, I3]
    // while Stage 2 simultaneously commits D1 (top 0->7)!
    dut.ms_out_accept_cnt_i = 4;
    dut.ms_lane_valid_i = 0x3;
    dut.ms_in_is_branch_i = 0x0;
    set_ms_pc(0, 0x6008); set_ms_payload(0, 0x62); set_ms_srat_lane(0, SRAT_NOP, 0, 0, 0, 0);
    set_ms_pc(1, 0x600C); set_ms_payload(1, 0x63); set_ms_srat_lane(1, SRAT_NOP, 0, 0, 0, 0);
    dut.eval();
    check(dut.ms_consumed_mask_o == 0x3, "ustate-P1-3: Stage 1 consumes remaining {I2, I3}");
    tick();  // D1 commits (top=7); [B0, I2, I3] enters Stage 2; defer_ctrl clears!
    check(dut.ms_srat_top_o == 7 && dut.ms_defer_valid_o == 0 && dut.ms_defer_bd_done_o == 0 &&
          dut.ms_out_valid_o == 0x7 && dut.ms_bd_slot_o == 0 &&
          get_ms_out_pc(0) == 0x6000 && get_ms_out_payload(0) == 0xB0 &&
          get_ms_out_pc(1) == 0x6008 && get_ms_out_pc(2) == 0x600C,
          "ustate-P1-3: D1 committed (top=7) & Stage 2 emits held B0 (bd=0) followed by I2, I3");

    dut.ms_lane_valid_i = 0x0;
    tick();  // B0 commits its SRAT_PUSH (top 7->6)!
    check(dut.ms_srat_top_o == 6,
          "ustate-P1-3: held B0 executed its SRAT_PUSH (top 7->6) and cleared defer_ctrl");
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
