// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w26_core_chimera_pack_lock.cpp
// Wave 26 Track 2B (P0-CHIM-01) Directed Verification Witness for:
//   1. `mosaic_chimera_ctrl` (Omni dual-bank, REQUIRE_CRC_EN=1, COLD_SHADOW_BANK_EN=1)
//   2. `mosaic_chimera_nano_mcu_fe` (Nano single-bank 2x 256x64 1RW SRAMs)
//
// Proves end-to-end:
//   - Full image Castagnoli CRC-32C + write-count integrity (zero-subword-4 &
//     omitted-subword-4 & empty-pack & tampered-payload rejection)
//   - Full 2-bit write-lock (`cfg_lock_i` in {01, 10, 11}), post-validate /
//     post-commit immutability, and simultaneous cfg+xcmd TOCTOU exclusion
//   - Complete table initialization on Nano (Pack A stale LUT/TPL entries in
//     1RW SRAM CANNOT execute under Pack B; unwritten TPL refs fail closed!)
//   - Atomic bank/pack switch via QUIESCING drain + cbc_inv_ack barrier on Omni
//   - Aborted-load fail-closed recovery on both Omni (shadow scrub, active Bank A
//     untouched) and Nano (fail-closed PACK_EMPTY, clean reload of Pack C)
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "Vmosaic_chimera_ctrl.h"
#include "Vmosaic_chimera_nano_mcu_fe.h"

double sc_time_stamp() { return 0.0; }

namespace {

int g_pass = 0;
int g_fail = 0;

#define CHECK(cond, fmt, ...) do {                                             \
  if (cond) {                                                                  \
    ++g_pass;                                                                  \
  } else {                                                                     \
    ++g_fail;                                                                  \
    std::fprintf(stderr, "  [FAIL] " fmt "\n", ##__VA_ARGS__);                 \
  }                                                                            \
} while (0)

// Reflected Castagnoli CRC-32C (0x82F63B78) over 1 byte
uint32_t crc32c_byte(uint32_t crc, uint8_t b) {
  uint32_t c = crc ^ uint32_t(b);
  for (int i = 0; i < 8; ++i) {
    c = (c >> 1) ^ ((c & 1U) ? 0x82F63B78U : 0U);
  }
  return c;
}

// Omni 80-bit tuple: {cfg_op[2:0], cfg_subword[2:0], cfg_idx[9:0], cfg_data[63:0]}
uint32_t crc32c_omni_step80(uint32_t crc, uint8_t op3, uint8_t sw3, uint16_t idx10, uint64_t data) {
  uint32_t c = crc;
  uint64_t lo = data;
  uint16_t hi = uint16_t(((uint16_t(op3 & 7U) << 13) | (uint16_t(sw3 & 7U) << 10) | (idx10 & 0x3FFU)));
  for (int i = 0; i < 80; ++i) {
    uint32_t bit = (i < 64) ? uint32_t((lo >> i) & 1ULL) : uint32_t((hi >> (i - 64)) & 1U);
    uint32_t fb = (c ^ bit) & 1U;
    c = (c >> 1) ^ (fb ? 0x82F63B78U : 0U);
  }
  return c;
}

// Nano 80-bit tuple: op(8b) || idx(8b) || data(64b LE)
uint32_t crc32c_nano_word(uint32_t crc, uint8_t op, uint8_t idx, uint64_t data) {
  uint32_t c = crc32c_byte(crc, op & 3U);
  c = crc32c_byte(c, idx);
  for (int b = 0; b < 8; ++b) {
    c = crc32c_byte(c, uint8_t((data >> (8 * b)) & 0xFFU));
  }
  return c;
}

constexpr uint32_t kMagicV1 = 0x43484D33U; // "CHM3"
constexpr uint32_t kMagicV2 = 0x43484D34U; // "CHM4"

// ============================================================================
// Part 1: Omni Dual-Bank Controller (`mosaic_chimera_ctrl`, REQUIRE_CRC_EN=1)
// ============================================================================
struct OmniHarness {
  Vmosaic_chimera_ctrl dut;

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  }

  void reset() {
    dut.clk_i = 0;
    dut.eval(); // run Verilator eval_initial() before setting defaulted ports
    dut.rst_n_i = 0;
    dut.cold_en_i = 1;
    dut.hw_caps_i = 0x0000FFFFU;
    dut.macro_inflight_i = 0;
    dut.cbc_inv_ack_i = 0;
    dut.cfg_lock_i = 0;
    dut.m2_wbq_busy_i = 0;
    dut.ext_cfg_valid_i = 0;
    dut.ext_cfg_op_i = 0;
    dut.ext_cfg_accepted_i = 0;
    dut.cfg_valid_i = 0;
    dut.cfg_op_i = 0;
    dut.cfg_idx_i = 0;
    dut.cfg_subword_i = 0;
    dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0;
    dut.xcmd_op_i = 0;
    dut.xcmd_arg_i = 0;
    for (int i = 0; i < 3; ++i) tick();
    dut.rst_n_i = 1;
    tick();
  }

  void xcmd(uint8_t op, uint64_t arg = 0) {
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i = op;
    dut.xcmd_arg_i = arg;
    tick();
    dut.xcmd_valid_i = 0;
    dut.eval();
  }

  void cfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut.cfg_valid_i = 1;
    dut.cfg_op_i = op;
    dut.cfg_idx_i = idx;
    dut.cfg_subword_i = sw;
    dut.cfg_data_i = data;
    tick();
    dut.cfg_valid_i = 0;
    dut.eval();
  }

  void finish_quiesce() {
    // 1st tick lowers cbc_inv_req_q; 2nd tick acks cbc_inv_ack_i with idle pipeline
    dut.cbc_inv_ack_i = 0;
    tick();
    dut.cbc_inv_ack_i = 1;
    tick();
    dut.cbc_inv_ack_i = 0;
    dut.eval();
  }

  void load_valid_pack(uint32_t hash, uint64_t payload0, uint64_t payload1) {
    xcmd(1, 0); // XCMD_STAGE
    uint32_t crc = 0xFFFFFFFFU;
    cfg(1, 0, 0, payload0);
    crc = crc32c_omni_step80(crc, 1, 0, 0, payload0);
    cfg(2, 0, 0, payload1);
    crc = crc32c_omni_step80(crc, 2, 0, 0, payload1);
    // Manifest sw0..sw4
    cfg(3, 0, 0, (uint64_t(hash) << 32) | uint64_t(hash));
    cfg(3, 0, 1, (0x01ULL << 32) | uint64_t(kMagicV2));
    cfg(3, 0, 2, (4ULL << 48) | (2ULL << 32) | (1ULL << 16) | 1ULL);
    cfg(3, 0, 3, 0ULL);
    cfg(3, 0, 4, (2ULL << 32) | uint64_t(~crc));
  }
};

void test_omni() {
  std::printf("=== Part 1: Omni Dual-Bank Controller (REQUIRE_CRC_EN=1) ===\n");
  OmniHarness h;
  h.reset();

  // O1: Omitting subword 4 under REQUIRE_CRC_EN=1 MUST fail with FAULT_CTRL_INTEGRITY(17)
  h.xcmd(1, 0);
  h.cfg(1, 0, 0, 0x1122334455667788ULL);
  h.cfg(3, 0, 0, (0xAAAABBBBULL << 32) | 0xAAAABBBBULL);
  h.cfg(3, 0, 1, (0x01ULL << 32) | uint64_t(kMagicV2));
  h.cfg(3, 0, 2, (4ULL << 48) | (2ULL << 32) | (1ULL << 16) | 1ULL);
  h.cfg(3, 0, 3, 0ULL);
  h.xcmd(2, 0); // VALIDATE without sw4
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 17 && h.dut.staged_state_o == 0,
        "O1: Omni REQUIRE_CRC_EN=1 rejects missing subword-4 with FAULT_CTRL_INTEGRITY (rej=%u fault=%u)",
        h.dut.xcmd_reject_o, h.dut.xcmd_fault_code_o);

  // O2: Zeroed subword 4 MUST NOT disable CRC checking!
  h.xcmd(1, 0);
  h.cfg(1, 0, 0, 0x1122334455667788ULL);
  h.cfg(3, 0, 0, (0xAAAABBBBULL << 32) | 0xAAAABBBBULL);
  h.cfg(3, 0, 1, (0x01ULL << 32) | uint64_t(kMagicV2));
  h.cfg(3, 0, 2, (4ULL << 48) | (2ULL << 32) | (1ULL << 16) | 1ULL);
  h.cfg(3, 0, 4, 0ULL); // attempted zero-bypass!
  h.xcmd(2, 0);
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 17,
        "O2: Omni rejects zeroed subword-4 bypass (rej=%u fault=%u)",
        h.dut.xcmd_reject_o, h.dut.xcmd_fault_code_o);

  // O3: Load Pack A with full CRC-32C + atomic QUIESCING barrier (macro_inflight_i blocks flip!)
  h.load_valid_pack(0xCAFE0001U, 0x1010101010101010ULL, 0x2020202020202020ULL);
  // Attempt simultaneous cfg_valid + XCMD_VALIDATE TOCTOU race: cfg MUST be rejected!
  h.dut.cfg_valid_i = 1;
  h.dut.cfg_op_i = 1;
  h.dut.cfg_idx_i = 3;
  h.dut.cfg_data_i = 0xDEADBEEFDEADBEEFULL;
  h.dut.xcmd_valid_i = 1;
  h.dut.xcmd_op_i = 2; // VALIDATE
  h.tick();
  bool toctou_cfg_rej = (h.dut.cfg_reject_o == 1);
  bool toctou_val_ok = (h.dut.xcmd_ok_o == 1 && h.dut.staged_state_o == 2);
  h.dut.cfg_valid_i = 0;
  h.dut.xcmd_valid_i = 0;
  h.dut.eval();
  CHECK(toctou_cfg_rej && toctou_val_ok,
        "O3a: Omni rejects simultaneous cfg_valid during XCMD_VALIDATE (cfg_rej=%d val_ok=%d)",
        int(toctou_cfg_rej), int(toctou_val_ok));

  // Post-validate write-lock: config write while PACK_VALIDATED MUST be rejected!
  h.cfg(1, 1, 0, 0xBAD0BAD0ULL);
  CHECK(h.dut.cfg_reject_o == 1 && h.dut.parse_prog_we_o == 0,
        "O3b: Omni rejects post-validate SRAM write while PACK_VALIDATED");

  // Activate with macro_inflight_i=1 -> MUST hold in PACK_QUIESCING until drained!
  h.dut.macro_inflight_i = 1;
  h.xcmd(3, 0); // XCMD_ACTIVATE
  CHECK(h.dut.pack_state_o == 4 && h.dut.freeze_admission_o == 1 && h.dut.active_valid_o == 0,
        "O3c: Omni enters PACK_QUIESCING and freezes admission");
  h.dut.cbc_inv_ack_i = 1;
  h.tick();
  h.tick();
  CHECK(h.dut.pack_state_o == 4 && h.dut.active_valid_o == 0,
        "O3d: Omni refuses atomic flip while macro_inflight_i==1");
  h.dut.macro_inflight_i = 0;
  h.tick();
  h.dut.cbc_inv_ack_i = 0;
  h.dut.eval();
  CHECK(h.dut.pack_state_o == 3 && h.dut.active_valid_o == 1 &&
        h.dut.active_pack_hash_o == 0xCAFE0001U && h.dut.active_bank_o == 0 && h.dut.decode_epoch_o == 1,
        "O3e: Omni atomically flips to Bank 0 Pack A once drained (state=%u hash=0x%x bank=%u ep=%u)",
        h.dut.pack_state_o, h.dut.active_pack_hash_o, h.dut.active_bank_o, h.dut.decode_epoch_o);

  // O4: Aborted / corrupted Bank B load scrubs shadow Bank 1 and preserves active Bank 0!
  h.xcmd(1, 0);
  CHECK(h.dut.cfg_bank_o == 1 && h.dut.active_bank_o == 0, "O4a: Shadow staging routes to bank 1");
  h.cfg(1, 0, 0, 0x9999999999999999ULL);
  h.cfg(3, 0, 0, (0xBAD00002ULL << 32) | 0xBAD00002ULL);
  h.cfg(3, 0, 1, (0x01ULL << 32) | uint64_t(kMagicV2));
  h.cfg(3, 0, 2, (4ULL << 48) | (2ULL << 32) | (1ULL << 16) | 1ULL);
  h.cfg(3, 0, 4, (1ULL << 32) | 0x12345678ULL); // deliberately wrong CRC!
  h.xcmd(2, 0); // VALIDATE -> MUST fail & scrub shadow Bank 1!
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 17 &&
        h.dut.cfg_stage_scrub_o == 1 && h.dut.uoc_bank_scrub_v_o == 1 && h.dut.uoc_bank_scrub_id_o == 1 &&
        h.dut.active_valid_o == 1 && h.dut.active_pack_hash_o == 0xCAFE0001U && h.dut.active_bank_o == 0,
        "O4b: Failed shadow Bank B validation scrubs Bank 1 & preserves active Bank 0 intact");

  // O5: Valid Bank B load + atomic swap + cfg_lock_i {01, 11} enforcement
  h.load_valid_pack(0xBEEF0002U, 0x3030303030303030ULL, 0x4040404040404040ULL);
  h.xcmd(2, 0);
  CHECK(h.dut.xcmd_ok_o == 1, "O5a: Valid Bank B passes strict CRC-32C validation");
  h.xcmd(3, 0);
  h.finish_quiesce();
  CHECK(h.dut.pack_state_o == 3 && h.dut.active_bank_o == 1 &&
        h.dut.active_pack_hash_o == 0xBEEF0002U && h.dut.decode_epoch_o == 2,
        "O5b: Atomic bank swap activated Bank 1 Pack B (bank=%u hash=0x%x ep=%u)",
        h.dut.active_bank_o, h.dut.active_pack_hash_o, h.dut.decode_epoch_o);

  // Lock 2'b01 (write-lock, switch-only): rejects STAGE/CFG, allows SWITCH_BANK B->A!
  h.dut.cfg_lock_i = 1;
  h.xcmd(1, 0);
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 18,
        "O5c: cfg_lock=01 rejects XCMD_STAGE with FAULT_CTRL_LOCKED(18)");
  h.cfg(1, 0, 0, 0x7777ULL);
  CHECK(h.dut.cfg_reject_o == 1, "O5d: cfg_lock=01 rejects config write");
  h.xcmd(7, 2); // SWITCH_BANK back to validated Bank 0
  CHECK(h.dut.xcmd_ok_o == 1 && h.dut.pack_state_o == 4,
        "O5e: cfg_lock=01 allows atomic SWITCH_BANK between validated banks");
  h.finish_quiesce();
  CHECK(h.dut.active_bank_o == 0 && h.dut.active_pack_hash_o == 0xCAFE0001U && h.dut.decode_epoch_o == 3,
        "O5f: SWITCH_BANK atomically restored Bank 0 Pack A");

  // Lock 2'b11 (full hard lock): rejects even SWITCH_BANK and INVALIDATE!
  h.dut.cfg_lock_i = 3;
  h.xcmd(7, 2);
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 18,
        "O5g: cfg_lock=11 rejects SWITCH_BANK with FAULT_CTRL_LOCKED(18)");
  h.xcmd(6, 0); // INVALIDATE
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 18 && h.dut.active_valid_o == 1,
        "O5h: cfg_lock=11 rejects INVALIDATE & keeps active pack locked");
}

// ============================================================================
// Part 2: Nano Single-Bank MCU Frontend (`mosaic_chimera_nano_mcu_fe`)
// ============================================================================
uint64_t make_nano_lut(bool valid, uint8_t cs_op, uint8_t glen, uint8_t ucnt, uint8_t tpl_idx) {
  return (valid ? 1ULL : 0ULL) |
         (uint64_t(cs_op & 7U) << 1) |
         (uint64_t(glen & 0xFU) << 4) |
         (uint64_t(ucnt & 3U) << 8) |
         (uint64_t(tpl_idx) << 10);
}

struct NanoHarness {
  Vmosaic_chimera_nano_mcu_fe dut;

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  }

  void reset() {
    dut.clk_i = 0;
    dut.eval();
    dut.rst_ni = 0;
    dut.dft_scan_en_i = 0;
    dut.mode_key_i = 1;
    dut.hw_caps_i = 0xFFU;
    dut.cfg_lock_i = 0;
    dut.macro_inflight_i = 0;
    dut.cfg_valid_i = 0;
    dut.cfg_op_i = 0;
    dut.cfg_idx_i = 0;
    dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0;
    dut.xcmd_op_i = 0;
    dut.xcmd_arg_i = 0;
    dut.guest_req_valid_i = 0;
    dut.guest_pc_i = 0x80000000ULL;
    dut.guest_bytes_i = 0;
    dut.branch_cond_i = 0;
    dut.cstack_flush_i = 0;
    dut.emit_ready_i = 1;
    dut.linmem_base_i = 0;
    dut.linmem_limit_i = 0;
    dut.linmem_check_valid_i = 0;
    dut.linmem_eff_off_i = 0;
    dut.linmem_static_off_i = 0;
    dut.linmem_access_sz_i = 0;
    for (int i = 0; i < 3; ++i) tick();
    dut.rst_ni = 1;
    tick();
  }

  void xcmd(uint8_t op, uint64_t arg = 0) {
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i = op;
    dut.xcmd_arg_i = arg;
    tick();
    dut.xcmd_valid_i = 0;
    dut.eval();
  }

  void cfg(uint8_t op, uint8_t idx, uint64_t data) {
    dut.cfg_valid_i = 1;
    dut.cfg_op_i = op;
    dut.cfg_idx_i = idx;
    dut.cfg_data_i = data;
    tick();
    dut.cfg_valid_i = 0;
    dut.eval();
  }

  struct Item { uint8_t op; uint8_t idx; uint64_t data; };

  uint32_t load_pack(const std::vector<Item>& items, bool do_validate = true, bool do_activate = true) {
    xcmd(7, 1); // BEGIN_LOAD
    uint32_t crc = 0xFFFFFFFFU;
    for (const auto& it : items) {
      cfg(it.op, it.idx, it.data);
      crc = crc32c_nano_word(crc, it.op, it.idx, it.data);
    }
    uint32_t final_crc = ~crc;
    cfg(2, 0, (0x01ULL << 32) | uint64_t(kMagicV1));
    cfg(3, 0, (uint64_t(items.size()) << 32) | uint64_t(final_crc));
    if (do_validate) xcmd(2, 0);
    if (do_activate) xcmd(3, 0);
    return final_crc;
  }

  // Probe a single guest opcode byte; returns {emitted, emit_word, trapped, trap_cause}
  struct ProbeRes { bool emitted; uint32_t word; bool trapped; uint8_t cause; };
  ProbeRes probe_guest(uint8_t opc) {
    dut.guest_req_valid_i = 1;
    dut.guest_pc_i = 0x80001000ULL;
    dut.guest_bytes_i = uint64_t(opc);
    ProbeRes r{false, 0, false, 0};
    for (int i = 0; i < 6; ++i) {
      tick();
      dut.guest_req_valid_i = 0;
      if (dut.trap_valid_o) {
        r.trapped = true;
        r.cause = dut.trap_cause_o;
        break;
      }
      if (dut.emit_valid_o) {
        r.emitted = true;
        r.word = dut.emit_bits_o;
        tick(); // consume emit
        break;
      }
    }
    return r;
  }
};

void test_nano() {
  std::printf("=== Part 2: Nano Single-Bank MCU Frontend ===\n");
  NanoHarness h;
  h.reset();

  // N1: Load Pack A defining opcode 0x20 -> TPL 5 (0x00100093 = addi x1, x0, 1)
  //     and opcode 0x21 -> TPL 6 (0x00200093 = addi x1, x0, 2)
  std::vector<NanoHarness::Item> packA = {
      {0, 0x20, make_nano_lut(true, 0, 1, 1, 5)},
      {0, 0x21, make_nano_lut(true, 0, 1, 1, 6)},
      {1, 5, 0x00100093ULL},
      {1, 6, 0x00200093ULL},
  };
  uint32_t crcA = h.load_pack(packA);
  CHECK(h.dut.active_valid_o == 1 && h.dut.active_pack_hash_o == crcA && h.dut.decode_epoch_o == 1,
        "N1a: Nano Pack A loaded & activated (active=%u ep=%u)", h.dut.active_valid_o, h.dut.decode_epoch_o);
  auto rA = h.probe_guest(0x20);
  CHECK(rA.emitted && rA.word == 0x00100093U && !rA.trapped,
        "N1b: Nano Pack A executes opcode 0x20 -> 0x00100093 (emit=%d w=0x%x)", rA.emitted, rA.word);

  // N2: Complete Table Initialization (Zero Stale SRAM Execution Across Pack Reload!)
  //     Load Pack B defining ONLY opcode 0x21 -> TPL 6 (0x00300093) AND opcode 0x22 -> UNWRITTEN TPL 5!
  //     1RW SRAM still physically contains Pack A's valid LUT[0x20] and TPL[5] words!
  std::vector<NanoHarness::Item> packB = {
      {0, 0x21, make_nano_lut(true, 0, 1, 1, 6)},
      {0, 0x22, make_nano_lut(true, 0, 1, 1, 5)}, // points at stale Pack A TPL[5], unwritten in Pack B!
      {1, 6, 0x00300093ULL},
  };
  h.load_pack(packB);
  CHECK(h.dut.active_valid_o == 1, "N2a: Nano Pack B loaded & activated");
  auto rB_ok = h.probe_guest(0x21);
  CHECK(rB_ok.emitted && rB_ok.word == 0x00300093U,
        "N2b: Nano Pack B executes its own opcode 0x21 -> 0x00300093");
  auto rB_stale_lut = h.probe_guest(0x20);
  CHECK(rB_stale_lut.trapped && rB_stale_lut.cause == 21 && !rB_stale_lut.emitted,
        "N2c: Stale Pack A LUT slot 0x20 in 1RW SRAM traps FAULT_UNKNOWN_OP(21) under Pack B (trap=%d cause=%u emit=%d)",
        rB_stale_lut.trapped, rB_stale_lut.cause, rB_stale_lut.emitted);
  auto rB_stale_tpl = h.probe_guest(0x22);
  CHECK(rB_stale_tpl.trapped && rB_stale_tpl.cause == 21 && !rB_stale_tpl.emitted,
        "N2d: LUT slot 0x22 referencing unwritten stale Pack A TPL[5] traps FAULT_UNKNOWN_OP(21) (trap=%d cause=%u emit=%d)",
        rB_stale_tpl.trapped, rB_stale_tpl.cause, rB_stale_tpl.emitted);

  // N3: Full 2-bit Write-Lock Enforcement (01, 10, 11) + Post-Commit Write Rejection
  for (uint8_t lk : {uint8_t(1), uint8_t(2), uint8_t(3)}) {
    h.dut.cfg_lock_i = lk;
    h.cfg(0, 0x30, make_nano_lut(true, 0, 1, 1, 6));
    CHECK(h.dut.cfg_reject_o == 1, "N3a: Nano cfg_lock=%u rejects config write", lk);
    h.xcmd(1, 0); // STAGE
    CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 18 && h.dut.active_valid_o == 1,
          "N3b: Nano cfg_lock=%u rejects XCMD_STAGE with FAULT_CTRL_LOCKED(18)", lk);
    h.xcmd(7, 1); // BEGIN_LOAD
    CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 18 && h.dut.active_valid_o == 1,
          "N3c: Nano cfg_lock=%u rejects BEGIN_LOAD with FAULT_CTRL_LOCKED(18)", lk);
    h.xcmd(6, 0); // INVALIDATE
    CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 18 && h.dut.active_valid_o == 1,
          "N3d: Nano cfg_lock=%u rejects INVALIDATE with FAULT_CTRL_LOCKED(18)", lk);
  }
  h.dut.cfg_lock_i = 0;
  // Post-commit write while unlocked & PACK_ACTIVE MUST also reject!
  h.cfg(0, 0x31, make_nano_lut(true, 0, 1, 1, 6));
  CHECK(h.dut.cfg_reject_o == 1, "N3e: Nano rejects post-commit config write while PACK_ACTIVE");

  // N4: Simultaneous cfg_valid + XCMD_VALIDATE TOCTOU race + post-validate lock
  h.xcmd(7, 1); // BEGIN_LOAD
  uint32_t crcC = 0xFFFFFFFFU;
  std::vector<NanoHarness::Item> packC = {
      {0, 0x40, make_nano_lut(true, 0, 1, 1, 8)},
      {1, 8, 0x00700093ULL},
  };
  for (const auto& it : packC) {
    h.cfg(it.op, it.idx, it.data);
    crcC = crc32c_nano_word(crcC, it.op, it.idx, it.data);
  }
  h.cfg(2, 0, (0x01ULL << 32) | uint64_t(kMagicV1));
  h.cfg(3, 0, (uint64_t(packC.size()) << 32) | uint64_t(~crcC));
  // Attempt TOCTOU: inject rogue LUT[0x99] on same cycle as XCMD_VALIDATE!
  h.dut.cfg_valid_i = 1;
  h.dut.cfg_op_i = 0;
  h.dut.cfg_idx_i = 0x99;
  h.dut.cfg_data_i = make_nano_lut(true, 0, 1, 1, 8);
  h.dut.xcmd_valid_i = 1;
  h.dut.xcmd_op_i = 2; // VALIDATE
  h.tick();
  bool n_toctou_rej = (h.dut.cfg_reject_o == 1);
  bool n_val_ok = (h.dut.xcmd_ok_o == 1 && h.dut.pack_state_o == 2);
  h.dut.cfg_valid_i = 0;
  h.dut.xcmd_valid_i = 0;
  h.dut.eval();
  CHECK(n_toctou_rej && n_val_ok,
        "N4a: Nano rejects simultaneous rogue cfg_valid during XCMD_VALIDATE (cfg_rej=%d val_ok=%d)",
        int(n_toctou_rej), int(n_val_ok));
  // Post-validate write while PACK_VALIDATED MUST reject!
  h.cfg(0, 0x99, make_nano_lut(true, 0, 1, 1, 8));
  CHECK(h.dut.cfg_reject_o == 1, "N4b: Nano rejects post-validate config write while PACK_VALIDATED");
  h.xcmd(3, 0); // ACTIVATE
  auto rRogue = h.probe_guest(0x99);
  CHECK(rRogue.trapped && rRogue.cause == 21 && !rRogue.emitted,
        "N4c: Rejected TOCTOU opcode 0x99 did NOT land in Nano LUT (trap=%d cause=%u)",
        rRogue.trapped, rRogue.cause);
  auto rC = h.probe_guest(0x40);
  CHECK(rC.emitted && rC.word == 0x00700093U, "N4d: Valid Pack C opcode 0x40 executes cleanly");

  // N5: Aborted / Interrupted Load Fail-Closed Recovery
  h.xcmd(7, 1); // BEGIN_LOAD drops Pack C atomically
  CHECK(h.dut.active_valid_o == 0 && h.dut.pack_state_o == 1,
        "N5a: BEGIN_LOAD atomically drops Pack C into PACK_STAGED");
  h.cfg(0, 0x50, make_nano_lut(true, 0, 1, 1, 9));
  // Premature ACTIVATE (interrupted load without VALIDATE!) -> MUST fail closed to PACK_EMPTY!
  h.xcmd(3, 0);
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 17 && h.dut.pack_state_o == 0,
        "N5b: Interrupted load premature ACTIVATE fails closed to PACK_EMPTY with FAULT_CTRL_INTEGRITY(17)");
  // Guest execution while PACK_EMPTY MUST trap FAULT_PACK_INACTIVE(22)!
  auto rEmpty = h.probe_guest(0x50);
  CHECK(rEmpty.trapped && rEmpty.cause == 22 && !rEmpty.emitted,
        "N5c: Guest execute after aborted load traps FAULT_PACK_INACTIVE(22) (trap=%d cause=%u)",
        rEmpty.trapped, rEmpty.cause);
  // Empty 0-write pack MUST reject with FAULT_CTRL_INTEGRITY(17)!
  h.xcmd(7, 1);
  h.cfg(2, 0, (0x01ULL << 32) | uint64_t(kMagicV1));
  h.cfg(3, 0, (0ULL << 32) | 0ULL);
  h.xcmd(2, 0);
  CHECK(h.dut.xcmd_reject_o == 1 && h.dut.xcmd_fault_code_o == 17 && h.dut.pack_state_o == 0,
        "N5d: Empty 0-write manifest rejected with FAULT_CTRL_INTEGRITY(17)");
  // Clean recovery: reload valid Pack C after aborted load -> MUST work & stale 0x50 MUST trap!
  h.load_pack(packC);
  CHECK(h.dut.active_valid_o == 1, "N5e: Clean recovery load of Pack C after abort succeeds");
  auto rStale50 = h.probe_guest(0x50);
  CHECK(rStale50.trapped && rStale50.cause == 21,
        "N5f: Partial aborted opcode 0x50 scrubbed and traps FAULT_UNKNOWN_OP(21)");
  auto rRec = h.probe_guest(0x40);
  CHECK(rRec.emitted && rRec.word == 0x00700093U,
        "N5g: Recovered Pack C opcode 0x40 executes cleanly (0x00700093)");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  test_omni();
  test_nano();
  std::printf("tb_w26_core_chimera_pack_lock: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
