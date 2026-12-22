// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w26_wcb_unit.cpp -- Wave 26 Track B Standalone Verilator Unit TB
//
// Exercises `rtl/core/mosaic_wcb.sv` (WCB_ENTRIES=4, PA_W=56, 64B lines):
//   - Directed corner-case tests covering coalescing, full-line 64B
//     zero-read-allocate drain, 8B sparse-beat serialized drain, hybrid drain,
//     unique-line draining-match stall, byte-exact younger-load forwarding,
//     partial-overlap hazard urgent drain, NC/IO MMIO non-forwarding, strict
//     NC/IO / aq_rl / Ztso ordering, external coherence snoop hit & urgent
//     drain, global `drain_all_i` strict FIFO barrier, capacity-miss FIFO
//     eviction, and idle/hint proactive draining.
//   - Independent backpressure, per-entry ownership, and exact-once device writes.
//   - 80,000 randomized stores with BEAT_DRAIN_EN=1 across line, beat, hybrid,
//     and changing route policies, or 20,000 in a line-only build. Both check
//     byte-exact memory and load snoops against a reference.
// ============================================================================

#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <vector>

#include "Vmosaic_wcb.h"

namespace {

constexpr uint64_t LINE_BYTES = 64;
constexpr uint64_t LINE_WORDS = 8;
constexpr uint64_t NUM_TEST_LINES = 16; // 1 KiB byte-exact reference space
constexpr uint64_t BASE_LINE_TAG = 0x123456000ULL;
constexpr uint8_t ROUTE_LINE = 0;
constexpr uint8_t ROUTE_BEAT = 3;
constexpr uint8_t ROUTE_SPARSE_BEATS = 1;

struct XorShift64 {
  uint64_t state;
  explicit XorShift64(uint64_t seed) : state(seed ? seed : 0x9e3779b97f4a7c15ULL) {}
  uint64_t next() {
    uint64_t x = state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    state = x;
    return x;
  }
};

struct WcbHarness {
  Vmosaic_wcb dut;
  uint64_t cycle = 0;
  uint64_t checks = 0;
  uint64_t errors = 0;

  // Byte-exact reference memory (updated at enq handshake) & backing memory
  // (updated strictly at drain_line / drain_beat handshake).
  std::array<std::array<uint8_t, LINE_BYTES>, NUM_TEST_LINES> ref_mem{};
  std::array<std::array<uint8_t, LINE_BYTES>, NUM_TEST_LINES> back_mem{};

  // Counters for test summary
  uint64_t total_enq_ops = 0;
  uint64_t total_line_drains = 0;
  uint64_t total_beat_drains = 0;
  uint64_t total_full_fwd_hits = 0;
  uint64_t total_partial_hazards = 0;
  uint64_t total_ext_snoop_hits = 0;
  uint64_t io_accepted = 0, device_writes = 0;
  bool io_owed = false;
  uint64_t io_pa = 0, io_data = 0;
  uint8_t io_be = 0;

  void check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      ++errors;
      if (errors <= 30) {
        std::fprintf(stderr, "[FAIL cyc=%llu] %s\n",
                     static_cast<unsigned long long>(cycle), msg.c_str());
      }
    }
  }

  static uint64_t make_pa(uint64_t line_idx, uint64_t word_idx, uint64_t byte_off = 0) {
    return ((BASE_LINE_TAG + line_idx) << 6) | ((word_idx & 7ULL) << 3) | (byte_off & 7ULL);
  }

  static int decode_line_idx(uint64_t line_tag) {
    if (line_tag < BASE_LINE_TAG || line_tag >= BASE_LINE_TAG + NUM_TEST_LINES) {
      return -1;
    }
    return static_cast<int>(line_tag - BASE_LINE_TAG);
  }

  void clear_inputs() {
    dut.enq_valid_i = 0;
    dut.enq_pa_i = 0;
    dut.enq_data_i = 0;
    dut.enq_be_i = 0;
    dut.enq_is_nc_io_i = 0;
    dut.enq_is_aq_rl_i = 0;
    dut.enq_ztso_i = 0;
    dut.idle_drain_en_i = 0;
    dut.drain_hint_i = 0;
    dut.ld_snoop_valid_i = 0;
    dut.ld_snoop_pa_i = 0;
    dut.ld_snoop_be_i = 0;
    dut.ext_snoop_valid_i = 0;
    dut.ext_snoop_pa_i = 0;
    dut.drain_all_i = 0;
    dut.drain_line_ready_i = 0;
    dut.drain_beat_ready_i = 0;
  }

  void eval() { dut.eval(); }

  void reset() {
    clear_inputs();
    dut.drain_beat_sel_i = ROUTE_LINE;
    io_owed = false;
    dut.clk = 0;
    dut.rst = 1;
    for (int i = 0; i < 4; ++i) {
      dut.clk = 0;
      dut.eval();
      dut.clk = 1;
      dut.eval();
      ++cycle;
    }
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();

    for (auto& line : ref_mem) line.fill(0);
    for (auto& line : back_mem) line.fill(0);
  }

  // Non-idempotent device. A second delivery of the same data counts twice.
  void device_write(bool line_port) {
    ++device_writes;
    check(io_owed, "MMIO write has a matching unconsumed enqueue");
    if (!io_owed) return;
    unsigned word = (io_pa >> 3) & 7;
    uint64_t data;
    if (line_port) {
      check(dut.drain_line_pa_o == (io_pa >> 6) &&
            dut.drain_line_be_o == (uint64_t(io_be) << (word * 8)), "MMIO line address and strobes");
      data = (uint64_t(dut.drain_line_data_o[word * 2 + 1]) << 32) |
             dut.drain_line_data_o[word * 2];
    } else {
      check(dut.drain_beat_pa_o == (io_pa & ~7ULL) && dut.drain_beat_be_o == io_be &&
            dut.drain_beat_last_o, "MMIO beat address, strobes and LAST");
      data = dut.drain_beat_data_o;
    }
    for (unsigned b = 0; b < 8; ++b) {
      if ((io_be >> b) & 1) check(uint8_t(data >> (b * 8)) == uint8_t(io_data >> (b * 8)),
                                  "MMIO byte value");
    }
    io_owed = false;
  }

  // Advance one clock cycle, capturing exact pre-edge handshakes to update
  // ref_mem and back_mem cleanly.
  void tick(bool update_models = true) {
    dut.clk = 0;
    dut.eval();

    // Sample combinational handshake state before posedge
    bool enq_hs = (dut.enq_valid_i != 0) && (dut.enq_ready_o != 0);
    uint64_t enq_pa = dut.enq_pa_i;
    uint64_t enq_data = dut.enq_data_i;
    uint8_t enq_be = static_cast<uint8_t>(dut.enq_be_i);

    bool line_hs = (dut.drain_line_valid_o != 0) && (dut.drain_line_ready_i != 0);
    bool beat_hs = (dut.drain_beat_valid_o != 0) && (dut.drain_beat_ready_i != 0);
    if (update_models && !dut.rst) {
      check(!(line_hs && beat_hs), "Both drain sinks accepted the same entry");
      if (line_hs && dut.drain_line_nc_io_o) device_write(true);
      if (beat_hs && dut.drain_beat_nc_io_o) device_write(false);
      if (enq_hs && enq_be && dut.enq_is_nc_io_i) {
        check(!io_owed, "Only one outstanding WCB MMIO entry");
        ++io_accepted;
        io_owed = true;
        io_pa = enq_pa;
        io_data = enq_data;
        io_be = enq_be;
      }
    }

    uint64_t line_pa_tag = dut.drain_line_pa_o;
    uint64_t line_be = dut.drain_line_be_o;
    uint32_t line_data_words[16];
    for (int i = 0; i < 16; ++i) {
      line_data_words[i] = dut.drain_line_data_o[i];
    }

    uint64_t beat_pa = dut.drain_beat_pa_o;
    uint64_t beat_data = dut.drain_beat_data_o;
    uint8_t beat_be = static_cast<uint8_t>(dut.drain_beat_be_o);

    if (dut.ext_snoop_valid_i && dut.ext_snoop_hit_o) {
      ++total_ext_snoop_hits;
    }

    // Rising edge
    dut.clk = 1;
    dut.eval();
    ++cycle;

    if (update_models && !dut.rst) {
      if (enq_hs) {
        ++total_enq_ops;
        int lidx = decode_line_idx(enq_pa >> 6);
        uint64_t widx = (enq_pa >> 3) & 7ULL;
        check(lidx >= 0, "enq line tag out of test range");
        if (lidx >= 0) {
          for (int b = 0; b < 8; ++b) {
            if ((enq_be >> b) & 1U) {
              ref_mem[static_cast<size_t>(lidx)][widx * 8 + static_cast<uint64_t>(b)] =
                  static_cast<uint8_t>((enq_data >> (b * 8)) & 0xFFU);
            }
          }
        }
      }

      if (line_hs) {
        ++total_line_drains;
        int lidx = decode_line_idx(line_pa_tag);
        check(lidx >= 0, "drain_line pa out of test range");
        if (lidx >= 0) {
          for (int byte_i = 0; byte_i < 64; ++byte_i) {
            if ((line_be >> byte_i) & 1ULL) {
              uint32_t w32 = line_data_words[byte_i / 4];
              uint8_t byte_val = static_cast<uint8_t>((w32 >> ((byte_i % 4) * 8)) & 0xFFU);
              back_mem[static_cast<size_t>(lidx)][static_cast<size_t>(byte_i)] = byte_val;
            }
          }
        }
      }
      if (beat_hs) {
        ++total_beat_drains;
        int lidx = decode_line_idx(beat_pa >> 6);
        uint64_t widx = (beat_pa >> 3) & 7ULL;
        check(lidx >= 0, "drain_beat pa out of test range");
        check(beat_be != 0, "drain_beat emitted zero-be beat!");
        if (lidx >= 0) {
          for (int b = 0; b < 8; ++b) {
            if ((beat_be >> b) & 1U) {
              back_mem[static_cast<size_t>(lidx)][widx * 8 + static_cast<uint64_t>(b)] =
                  static_cast<uint8_t>((beat_data >> (b * 8)) & 0xFFU);
            }
          }
        }
      }
    }

    dut.clk = 0;
    dut.eval();
    if (update_models && !dut.rst && dut.wcb_empty_o && io_owed) {
      check(false, "MMIO entry retired before a device write");
    }
  }

  uint64_t read_word(const std::array<std::array<uint8_t, LINE_BYTES>, NUM_TEST_LINES>& mem,
                     uint64_t line_idx, uint64_t word_idx) const {
    uint64_t val = 0;
    for (int b = 0; b < 8; ++b) {
      val |= static_cast<uint64_t>(mem[line_idx][word_idx * 8 + static_cast<uint64_t>(b)]) << (b * 8);
    }
    return val;
  }

  void verify_mem_equal(const std::string& tag) {
    for (size_t l = 0; l < NUM_TEST_LINES; ++l) {
      for (size_t b = 0; b < LINE_BYTES; ++b) {
        if (back_mem[l][b] != ref_mem[l][b]) {
          char buf[192];
          std::snprintf(buf, sizeof(buf),
                        "%s: mem mismatch line=%zu byte=%zu back=0x%02x ref=0x%02x",
                        tag.c_str(), l, b, back_mem[l][b], ref_mem[l][b]);
          check(false, buf);
          return;
        }
      }
    }
    check(true, tag + ": back_mem == ref_mem");
  }

  // Probe younger-load snoop and verify exact byte consistency with ref_mem & back_mem
  void verify_ld_snoop(uint64_t line_idx, uint64_t word_idx, uint8_t be, const std::string& ctx) {
    dut.ld_snoop_valid_i = 1;
    dut.ld_snoop_pa_i = make_pa(line_idx, word_idx);
    dut.ld_snoop_be_i = be;
    eval();

    uint64_t ref_w = read_word(ref_mem, line_idx, word_idx);
    uint64_t back_w = read_word(back_mem, line_idx, word_idx);

    if (dut.ld_snoop_full_fwd_o) {
      ++total_full_fwd_hits;
      check(dut.ld_snoop_hit_line_o && dut.ld_snoop_hit_word_o && !dut.ld_snoop_partial_hazard_o,
            ctx + ": full_fwd implies hit_line && hit_word && !partial_hazard");
      for (int b = 0; b < 8; ++b) {
        if ((be >> b) & 1U) {
          uint8_t got = static_cast<uint8_t>((dut.ld_snoop_fwd_data_o >> (b * 8)) & 0xFFU);
          uint8_t exp = static_cast<uint8_t>((ref_w >> (b * 8)) & 0xFFU);
          if (got != exp) {
            char buf[192];
            std::snprintf(buf, sizeof(buf),
                          "%s: stale full_fwd line=%llu word=%llu byte=%d got=0x%02x exp=0x%02x",
                          ctx.c_str(), static_cast<unsigned long long>(line_idx),
                          static_cast<unsigned long long>(word_idx), b, got, exp);
            check(false, buf);
          }
        }
      }
    } else if (dut.ld_snoop_partial_hazard_o) {
      ++total_partial_hazards;
      check(dut.ld_snoop_hit_line_o && dut.ld_snoop_hit_word_o,
            ctx + ": partial_hazard implies hit_line && hit_word");
    } else {
      check(!dut.ld_snoop_hit_word_o, ctx + ": neither full_fwd nor partial_hazard => !hit_word");
      for (int b = 0; b < 8; ++b) {
        if ((be >> b) & 1U) {
          uint8_t got = static_cast<uint8_t>((back_w >> (b * 8)) & 0xFFU);
          uint8_t exp = static_cast<uint8_t>((ref_w >> (b * 8)) & 0xFFU);
          if (got != exp) {
            char buf[192];
            std::snprintf(buf, sizeof(buf),
                          "%s: stale backing read line=%llu word=%llu byte=%d back=0x%02x ref=0x%02x",
                          ctx.c_str(), static_cast<unsigned long long>(line_idx),
                          static_cast<unsigned long long>(word_idx), b, got, exp);
            check(false, buf);
          }
        }
      }
    }
  }

  void drain_all_and_check(const std::string& tag) {
    clear_inputs();
    dut.drain_all_i = 1;
    dut.drain_line_ready_i = dut.drain_beat_sel_i != ROUTE_BEAT;
    dut.drain_beat_ready_i = dut.drain_beat_sel_i != ROUTE_LINE;
    int guard = 0;
    while (!dut.wcb_empty_o && guard < 200) {
      eval();
      check(dut.enq_ready_o == 0, tag + ": drain_all_i must block enq_ready_o");
      tick();
      ++guard;
    }
    check(dut.wcb_empty_o == 1, tag + ": WCB drained to empty");
    dut.drain_all_i = 0;
    dut.drain_line_ready_i = 0;
    dut.drain_beat_ready_i = 0;
    eval();
    verify_mem_equal(tag);
  }

  // --------------------------------------------------------------------------
  // Directed Tests
  // --------------------------------------------------------------------------
  void test_directed_all() {
    // T1: Reset & Idle invariants
    reset();
    check(dut.wcb_empty_o == 1 && dut.wcb_full_o == 0 && dut.wcb_cnt_o == 0, "T1: reset empty");
    check(dut.drain_line_valid_o == 0 && dut.drain_beat_valid_o == 0, "T1: reset no drain");
    check(dut.o_coalesce_ctr == 0 && dut.o_full_line_drain_ctr == 0, "T1: reset counters 0");

    // T2: Byte-by-byte coalescing + newer overwrite + load forwarding & partial hazard
    clear_inputs();
    dut.enq_valid_i = 1;
    dut.enq_pa_i = make_pa(0, 2);
    dut.enq_data_i = 0x00000000AABBCCDDULL;
    dut.enq_be_i = 0x0F; // bytes 0..3
    eval();
    check(dut.enq_ready_o == 1, "T2: initial alloc ready");
    tick();

    // Check partial overlap hazard on bytes 0..7 (only 0..3 present)
    clear_inputs();
    dut.ld_snoop_valid_i = 1;
    dut.ld_snoop_pa_i = make_pa(0, 2);
    dut.ld_snoop_be_i = 0xFF;
    eval();
    check(dut.ld_snoop_hit_line_o == 1 && dut.ld_snoop_hit_word_o == 1 &&
          dut.ld_snoop_full_fwd_o == 0 && dut.ld_snoop_partial_hazard_o == 1,
          "T2: partial overlap asserts partial_hazard && !full_fwd");

    // Check full forwarding on bytes 0..3 (exact match)
    dut.ld_snoop_be_i = 0x0F;
    eval();
    check(dut.ld_snoop_full_fwd_o == 1 && dut.ld_snoop_partial_hazard_o == 0 &&
          ((dut.ld_snoop_fwd_data_o & 0xFFFFFFFFULL) == 0xAABBCCDDULL),
          "T2: full_fwd returns exact bytes 0..3");

    // Check zero-be load snoop defensive behavior
    dut.ld_snoop_be_i = 0x00;
    eval();
    check(dut.ld_snoop_hit_line_o == 1 && dut.ld_snoop_hit_word_o == 0 &&
          dut.ld_snoop_full_fwd_o == 0 && dut.ld_snoop_partial_hazard_o == 0,
          "T2: zero-be load snoop does not spuriously forward");

    // Coalesce upper 4 bytes + overwrite byte 1 (keep bytes 0,2,3 intact!)
    dut.ld_snoop_valid_i = 0;
    dut.enq_valid_i = 1;
    dut.enq_pa_i = make_pa(0, 2);
    dut.enq_data_i = 0x11223344DEAD55FFULL;
    dut.enq_be_i = 0xF2; // bytes 7..4 and byte 1
    eval();
    check(dut.enq_ready_o == 1, "T2: coalesce ready");
    tick();
    check(dut.wcb_cnt_o == 1 && dut.o_coalesce_ctr == 1, "T2: coalesced into same entry");

    // Verify full 64-bit forwarded word: 0x11223344_AA_BB_55_DD
    clear_inputs();
    dut.ld_snoop_valid_i = 1;
    dut.ld_snoop_pa_i = make_pa(0, 2);
    dut.ld_snoop_be_i = 0xFF;
    eval();
    check(dut.ld_snoop_full_fwd_o == 1 && dut.ld_snoop_fwd_data_o == 0x11223344AABB55DDULL,
          "T2: byte-exact merged forwarding after overwrite");
    drain_all_and_check("T2");

    // T3: Full 64B line completion -> immediate high-priority full-line drain
    //     + draining-line enqueue stall (Unique Line Invariant!)
    reset();
    for (uint64_t w = 0; w < 8; ++w) {
      clear_inputs();
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(3, w);
      dut.enq_data_i = 0xCAFE000000000000ULL | (w << 8) | (w + 1);
      dut.enq_be_i = 0xFF;
      eval();
      check(dut.enq_ready_o == 1, "T3: full-line build word ready");
      tick();
    }
    clear_inputs();
    eval();
    check(dut.drain_line_valid_o == 1 && dut.drain_line_full_o == 1 &&
          dut.drain_line_be_o == ~0ULL && dut.drain_line_pa_o == (BASE_LINE_TAG + 3),
          "T3: full 64B line immediately triggers zero-read-allocate drain");

    // Attempt incoming store to the SAME currently draining line 3 -> MUST STALL!
    dut.enq_valid_i = 1;
    dut.enq_pa_i = make_pa(3, 0);
    dut.enq_data_i = 0x9999999999999999ULL;
    dut.enq_be_i = 0xFF;
    eval();
    check(dut.enq_ready_o == 0, "T3: store matching draining line MUST stall (unique line invariant)");

    // Complete 64B line drain while store is waiting
    dut.drain_line_ready_i = 1;
    tick();
    check(dut.o_full_line_drain_ctr == 1 && dut.wcb_empty_o == 1, "T3: full line drained, ctr=1");

    // Now the waiting store to line 3 can enter cleanly!
    dut.drain_line_ready_i = 0;
    eval();
    check(dut.enq_ready_o == 1, "T3: post-drain store to line 3 accepted");
    tick();
    drain_all_and_check("T3");

    // T4: Sparse 8B active-beat serialized drain skips zero-be words cleanly
    reset();
    dut.drain_beat_sel_i = ROUTE_BEAT;
    const uint64_t sparse_words[3] = {1, 4, 7};
    for (int i = 0; i < 3; ++i) {
      clear_inputs();
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(5, sparse_words[i]);
      dut.enq_data_i = 0xA000000000000000ULL + (sparse_words[i] * 0x11111111ULL);
      dut.enq_be_i = static_cast<uint8_t>(0x0F << (i % 2 ? 4 : 0));
      eval();
      check(dut.enq_ready_o == 1, "T4: sparse word enqueue");
      tick();
    }
    clear_inputs();
    dut.drain_hint_i = 1;
    tick(); // launch drain
    dut.drain_hint_i = 0;
    dut.drain_beat_ready_i = 1;

    for (int i = 0; i < 3; ++i) {
      eval();
      check(dut.drain_beat_valid_o == 1, "T4: beat valid");
      check(dut.drain_beat_pa_o == make_pa(5, sparse_words[i]), "T4: sparse beat PA exact");
      check(dut.drain_beat_last_o == (i == 2 ? 1 : 0), "T4: sparse beat last flag exact");
      if (i > 0) {
        check(dut.drain_line_valid_o == 0, "T4: line port suppressed mid-beat-drain");
        // Verify already-drained word 1 no longer claims word-hit in WCB, while word 7 still forwards!
        verify_ld_snoop(5, 1, 0x0F, "T4_mid_drained");
        verify_ld_snoop(5, 7, 0x0F, "T4_mid_undrained");
        dut.ld_snoop_valid_i = 0;
      }
      tick();
    }
    check(dut.wcb_empty_o == 1, "T4: empty after 3 sparse beats");
    verify_mem_equal("T4");

    // T5: Strict Ordering (NC/IO, aq_rl, Ztso) never coalesces or reorders across older stores
    for (int mode = 0; mode < 3; ++mode) {
      reset();
      // Buffer two older cacheable lines (line 1 and line 2)
      for (uint64_t l = 1; l <= 2; ++l) {
        clear_inputs();
        dut.enq_valid_i = 1;
        dut.enq_pa_i = make_pa(l, 0);
        dut.enq_data_i = 0x5500000000000000ULL | l;
        dut.enq_be_i = 0xFF;
        tick();
      }
      uint32_t coal_before = dut.o_coalesce_ctr;

      // Present strict store to SAME line 1 (would coalesce if buggy!)
      clear_inputs();
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(1, 0);
      dut.enq_data_i = 0x7777777700000000ULL | static_cast<uint64_t>(mode);
      dut.enq_be_i = 0xFF;
      dut.enq_is_nc_io_i = (mode == 0) ? 1 : 0;
      dut.enq_is_aq_rl_i = (mode == 1) ? 1 : 0;
      dut.enq_ztso_i     = (mode == 2) ? 1 : 0;
      eval();
      check(dut.enq_ready_o == 0, "T5: strict store must stall while older entries buffered");

      // Older entries must drain in strict FIFO order: line 1 then line 2
      std::vector<uint64_t> drained_order;
      dut.drain_line_ready_i = 1;
      for (int step = 0; step < 10 && !dut.wcb_empty_o; ++step) {
        eval();
        if (dut.drain_line_valid_o) {
          drained_order.push_back(dut.drain_line_pa_o - BASE_LINE_TAG);
          check(dut.drain_line_nc_io_o == 0 && dut.drain_line_aq_rl_o == 0,
                "T5: older cacheable lines drain before strict store");
        }
        tick();
      }
      check(drained_order.size() == 2 && drained_order[0] == 1 && drained_order[1] == 2,
            "T5: older entries drained in strict FIFO order");
      check(dut.wcb_empty_o == 1, "T5: empty before strict store enters");

      // Now strict store enters alone
      dut.drain_line_ready_i = 0;
      eval();
      check(dut.enq_ready_o == 1, "T5: strict store accepted when empty");
      tick();
      check(dut.wcb_cnt_o == 1 && dut.o_coalesce_ctr == coal_before,
            "T5: strict store never coalesces");
      check(dut.drain_line_valid_o == 1 &&
            dut.drain_line_nc_io_o == (mode == 0 ? 1 : 0) &&
            dut.drain_line_aq_rl_o == (mode == 1 ? 1 : 0) &&
            dut.drain_line_full_o == 0,
            "T5: strict store immediately draining with exact flags");

      // Check NC/IO does NOT allow younger-load forwarding!
      if (mode == 0) {
        dut.ld_snoop_valid_i = 1;
        dut.ld_snoop_pa_i = make_pa(1, 0);
        dut.ld_snoop_be_i = 0xFF;
        eval();
        check(dut.ld_snoop_full_fwd_o == 0 && dut.ld_snoop_partial_hazard_o == 1,
              "T5: NC/IO entry blocks load forwarding (forces partial_hazard)");
        dut.ld_snoop_valid_i = 0;
      }

      // Younger cacheable store MUST wait while strict store is still draining!
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(9, 0);
      dut.enq_data_i = 0x1234ULL;
      dut.enq_be_i = 0xFF;
      dut.enq_is_nc_io_i = 0;
      dut.enq_is_aq_rl_i = 0;
      dut.enq_ztso_i = 0;
      eval();
      check(dut.enq_ready_o == 0, "T5: younger store blocked until strict store finishes");

      // Drain strict store
      dut.drain_line_ready_i = 1;
      tick();
      check(dut.wcb_empty_o == 1, "T5: strict store drained");
      verify_mem_equal("T5");
    }

    // T6: External coherence snoop hit, enqueue block, & urgent priority drain
    reset();
    for (uint64_t l = 0; l < 3; ++l) {
      clear_inputs();
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(l, 0);
      dut.enq_data_i = 0xE000ULL + l;
      dut.enq_be_i = 0xFF;
      tick();
    }
    clear_inputs();
    dut.ext_snoop_valid_i = 1;
    dut.ext_snoop_pa_i = make_pa(2, 5); // youngest entry (line 2)
    dut.enq_valid_i = 1;
    dut.enq_pa_i = make_pa(2, 1);
    dut.enq_be_i = 0xFF;
    eval();
    check(dut.ext_snoop_hit_o == 1, "T6: ext_snoop_hit_o detects line 2");
    check(dut.enq_ready_o == 0, "T6: ext_snoop_valid_i blocks enqueue/coalesce");
    tick(); // marks line 2 urgent & launches drain on line 2!

    eval();
    check(dut.drain_line_valid_o == 1 && dut.drain_line_pa_o == (BASE_LINE_TAG + 2),
          "T6: ext_snoop urgent drain prioritizes snooped line 2 immediately");
    dut.drain_line_ready_i = 1;
    tick();
    eval();
    check(dut.ext_snoop_hit_o == 0, "T6: ext_snoop_hit_o clears immediately after urgent drain");
    drain_all_and_check("T6");

    // T7: Global `drain_all_i` enforces strict FIFO age order even when younger entry is full-line!
    reset();
    // Line 4 (oldest, partial), then Line 5 (full 64B line, wait: keep line 4 draining blocked first?
    // Actually: enqueue line 4 (partial), line 6 (partial), line 7 (partial), line 8 (partial),
    // then assert drain_all_i and verify exact FIFO drain order 4 -> 6 -> 7 -> 8!
    const uint64_t fifo_lines[4] = {4, 6, 7, 8};
    for (int i = 0; i < 4; ++i) {
      clear_inputs();
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(fifo_lines[i], 0);
      dut.enq_data_i = 0xF000ULL + fifo_lines[i];
      dut.enq_be_i = 0x0F;
      tick();
    }
    check(dut.wcb_full_o == 1, "T7: WCB full with 4 entries");
    clear_inputs();
    dut.drain_all_i = 1;
    dut.drain_line_ready_i = 1;
    std::vector<uint64_t> bar_order;
    for (int step = 0; step < 10 && !dut.wcb_empty_o; ++step) {
      eval();
      check(dut.enq_ready_o == 0, "T7: drain_all_i blocks enq");
      if (dut.drain_line_valid_o) {
        bar_order.push_back(dut.drain_line_pa_o - BASE_LINE_TAG);
      }
      tick();
    }
    check(bar_order.size() == 4 && bar_order[0] == 4 && bar_order[1] == 6 &&
          bar_order[2] == 7 && bar_order[3] == 8,
          "T7: drain_all_i drains all 4 entries in strict FIFO age order");
    verify_mem_equal("T7");

    // T8: Capacity-miss FIFO age eviction when full
    reset();
    for (uint64_t l = 0; l < 4; ++l) {
      clear_inputs();
      dut.enq_valid_i = 1;
      dut.enq_pa_i = make_pa(l, 0);
      dut.enq_data_i = 0xC000ULL + l;
      dut.enq_be_i = 0x0F;
      tick();
    }
    check(dut.wcb_full_o == 1 && dut.drain_line_valid_o == 0, "T8: 4 partial entries open");

    // Present miss to line 10 while full -> stalls and evicts oldest (line 0)
    clear_inputs();
    dut.enq_valid_i = 1;
    dut.enq_pa_i = make_pa(10, 0);
    dut.enq_data_i = 0xC00AULL;
    dut.enq_be_i = 0xFF;
    eval();
    check(dut.enq_ready_o == 0, "T8: full miss stalls");
    tick(); // triggers capacity eviction of oldest entry (line 0)
    eval();
    check(dut.drain_line_valid_o == 1 && dut.drain_line_pa_o == (BASE_LINE_TAG + 0),
          "T8: capacity eviction picks oldest line 0");
    dut.drain_line_ready_i = 1;
    tick(); // line 0 drains
    dut.drain_line_ready_i = 0;
    eval();
    check(dut.enq_ready_o == 1, "T8: after evicting line 0, line 10 accepted");
    tick();
    drain_all_and_check("T8");

    // T9: Proactive idle drain timer
    reset();
    clear_inputs();
    dut.enq_valid_i = 1;
    dut.enq_pa_i = make_pa(11, 3);
    dut.enq_data_i = 0x1D1E0000ULL;
    dut.enq_be_i = 0xFF;
    tick();

    // Without idle_drain_en_i, entry stays open
    clear_inputs();
    for (int i = 0; i < 15; ++i) tick();
    check(dut.drain_line_valid_o == 0 && dut.wcb_cnt_o == 1, "T9: idle_drain_en_i=0 holds entry");

    // Enable idle_drain_en_i -> triggers drain after IDLE_THRESH (8) cycles
    dut.idle_drain_en_i = 1;
    int wait_c = 0;
    while (!dut.drain_line_valid_o && wait_c < 20) {
      tick();
      ++wait_c;
    }
    check(dut.drain_line_valid_o == 1 && wait_c <= 10, "T9: idle_drain_en_i triggers proactive drain");
    dut.drain_line_ready_i = 1;
    tick();
    check(dut.wcb_empty_o == 1, "T9: idle entry drained");
    verify_mem_equal("T9");
  }

  void test_drain_owner(bool beat_supported) {
    for (unsigned route = 0; route < 4; ++route) {
      for (unsigned full = 0; full < 2; ++full) {
        reset();
        dut.drain_beat_sel_i = route;
        const bool use_beats = beat_supported && ((route >> full) & 1U);
        const unsigned words = full ? 8 : 1;
        uint64_t before_line = total_line_drains, before_beat = total_beat_drains;
        uint64_t before_device = device_writes;
        for (unsigned w = 0; w < words; ++w) {
          dut.enq_valid_i = 1;
          dut.enq_pa_i = make_pa(0, full ? w : 3);
          dut.enq_data_i = 0xABCD123400000001ULL + w;
          dut.enq_be_i = full ? 0xFF : 0xA5;
          dut.enq_is_nc_io_i = !full;
          tick();
        }
        clear_inputs();
        for (unsigned w = 0; w < (use_beats ? words : 1); ++w) {
          // Backpressure the owner while the other sink is ready. Change the
          // requested route between every beat, including a stalled LAST.
          dut.drain_beat_sel_i = route ^ 3U;
          dut.drain_line_ready_i = use_beats;
          dut.drain_beat_ready_i = !use_beats;
          for (unsigned stall = 0; stall < 3; ++stall) {
            eval();
            check(bool(dut.drain_line_valid_o) == !use_beats &&
                  bool(dut.drain_beat_valid_o) == use_beats, "Single drain owner held while stalled");
            if (use_beats) {
              check(dut.drain_beat_pa_o == make_pa(0, full ? w : 3) &&
                    bool(dut.drain_beat_last_o) == (w + 1 == words), "Stalled beat identity and LAST");
            }
            tick();
          }
          dut.drain_line_ready_i = dut.drain_beat_ready_i = 1;
          tick();
        }
        tick();
        check(dut.wcb_empty_o && total_line_drains - before_line == (use_beats ? 0U : 1U) &&
              total_beat_drains - before_beat == (use_beats ? words : 0U), "Exact drain count under both READYs");
        check(device_writes - before_device == (full ? 0U : 1U), "Exactly one MMIO side effect");
        verify_mem_equal("owner");
      }
    }
  }

  // --------------------------------------------------------------------------
  // Randomized Stress Engine
  //   mode 0: pure 64B full-line drain port
  //   mode 1: pure 8B active-beat drain port
  //   mode 2: hybrid dynamic (64B line port for full lines, 8B beat port for partial)
  //   mode 3: arbitrary per-cycle route and independent backpressure
  // --------------------------------------------------------------------------
  void run_random_stress(int drain_mode, uint64_t target_ops, uint64_t seed, const std::string& label) {
    reset();
    dut.drain_beat_sel_i = drain_mode == 0 ? ROUTE_LINE :
                          (drain_mode == 1 ? ROUTE_BEAT : ROUTE_SPARSE_BEATS);
    XorShift64 rng(seed);

    uint64_t ops_done = 0;
    uint64_t start_enq = total_enq_ops;
    bool pending_enq = false;
    uint64_t pend_pa = 0;
    uint64_t pend_data = 0;
    uint8_t pend_be = 0;
    bool pend_nc_io = false;
    bool pend_aq_rl = false;
    bool pend_ztso = false;

    uint64_t safety_cycles = 0;
    const uint64_t max_cycles = target_ops * 25 + 20000;

    while ((total_enq_ops - start_enq) < target_ops && safety_cycles < max_cycles) {
      ++safety_cycles;
      clear_inputs();

      // Generate a new store if none is pending (keep stalled store stable like st_fifo head!)
      if (!pending_enq && ((rng.next() & 7ULL) != 0)) {
        pending_enq = true;
        // Bias line selection to encourage heavy coalescing, full-line fills, and capacity misses
        uint64_t line_idx = ((rng.next() & 3ULL) == 0)
                                ? (rng.next() % NUM_TEST_LINES)
                                : (rng.next() % 6ULL);
        uint64_t word_idx = rng.next() & 7ULL;
        pend_pa = make_pa(line_idx, word_idx, rng.next() & 7ULL);
        pend_data = rng.next();

        uint64_t be_sel = rng.next() & 7ULL;
        if (be_sel <= 3) {
          pend_be = 0xFF;
        } else if (be_sel == 4) {
          pend_be = 0x0F;
        } else if (be_sel == 5) {
          pend_be = 0xF0;
        } else if (be_sel == 6) {
          pend_be = static_cast<uint8_t>(1U << (rng.next() & 7ULL));
        } else {
          pend_be = static_cast<uint8_t>(rng.next() & 0xFFU);
          if (pend_be == 0 && (rng.next() & 3ULL) != 0) pend_be = 0x3C;
        }

        uint64_t ord_roll = rng.next() & 63ULL;
        pend_nc_io = (ord_roll == 0);
        pend_aq_rl = (ord_roll == 1);
        pend_ztso  = (ord_roll == 2);
      }

      if (pending_enq) {
        dut.enq_valid_i = 1;
        dut.enq_pa_i = pend_pa;
        dut.enq_data_i = pend_data;
        dut.enq_be_i = pend_be;
        dut.enq_is_nc_io_i = pend_nc_io ? 1 : 0;
        dut.enq_is_aq_rl_i = pend_aq_rl ? 1 : 0;
        dut.enq_ztso_i = pend_ztso ? 1 : 0;
      }

      // Random barriers, external snoops, idle/hint controls
      dut.drain_all_i = ((rng.next() & 63ULL) == 0) ? 1 : 0;
      dut.ext_snoop_valid_i = ((rng.next() & 31ULL) == 0) ? 1 : 0;
      dut.ext_snoop_pa_i = make_pa(rng.next() % NUM_TEST_LINES, rng.next() & 7ULL);
      dut.idle_drain_en_i = ((rng.next() & 1ULL) == 0) ? 1 : 0;
      dut.drain_hint_i = ((rng.next() & 15ULL) == 0) ? 1 : 0;

      // Continuous younger-load snoop verification every cycle!
      uint64_t ld_line = ((rng.next() & 1ULL) == 0) ? (rng.next() % 6ULL) : (rng.next() % NUM_TEST_LINES);
      uint64_t ld_word = rng.next() & 7ULL;
      uint8_t ld_be = static_cast<uint8_t>(rng.next() & 0xFFU);
      if (ld_be == 0) ld_be = 0xFF;
      verify_ld_snoop(ld_line, ld_word, ld_be, label);

      // Independently stalled sinks in mixed mode, including simultaneous READY.
      bool ready_roll = ((rng.next() & 3ULL) != 0); // 75% downstream ready, 25% backpressure
      if (drain_mode == 0) {
        dut.drain_line_ready_i = ready_roll ? 1 : 0;
        dut.drain_beat_ready_i = 0;
      } else if (drain_mode == 1) {
        dut.drain_line_ready_i = 0;
        dut.drain_beat_ready_i = ready_roll ? 1 : 0;
      } else {
        dut.drain_line_ready_i = ready_roll;
        dut.drain_beat_ready_i = ((rng.next() & 3ULL) != 0);
        if (drain_mode == 3) dut.drain_beat_sel_i = rng.next() & 3U;
      }

      eval();
      // Check strict invariants live
      if (dut.drain_all_i || dut.ext_snoop_valid_i) {
        check(dut.enq_ready_o == 0, label + ": barrier/ext_snoop must block enq_ready_o");
      }
      if (pending_enq && (pend_nc_io || pend_aq_rl || pend_ztso) && !dut.wcb_empty_o) {
        check(dut.enq_ready_o == 0, label + ": strict store must stall when !wcb_empty_o");
      }

      bool accepted = pending_enq && (dut.enq_ready_o != 0);
      tick();
      if (accepted) {
        pending_enq = false;
        ++ops_done;
      }

      // Whenever WCB naturally empties, full backing memory MUST equal reference memory!
      if (dut.wcb_empty_o && ((ops_done & 255ULL) == 0)) {
        verify_mem_equal(label + "_quiescent");
      }
    }

    check((total_enq_ops - start_enq) == target_ops,
          label + ": completed all target randomized enqueue ops without deadlock");
    if (drain_mode == 3) dut.drain_beat_sel_i = ROUTE_SPARSE_BEATS;
    drain_all_and_check(label + "_final");
  }
};

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  WcbHarness h;
  const bool line_only_build = argc == 2 && std::string(argv[1]) == "--line-only-build";

  h.test_drain_owner(!line_only_build);
  if (!line_only_build) h.test_directed_all();
  h.run_random_stress(0, 20000, 0x2601ULL, "stress_line64b");
  if (!line_only_build) {
    h.run_random_stress(1, 20000, 0x2602ULL, "stress_beat8b");
    h.run_random_stress(2, 20000, 0x2603ULL, "stress_hybrid");
    h.run_random_stress(3, 20000, 0x2604ULL, "stress_changing_route");
  }
  h.check(h.io_accepted == h.device_writes && !h.io_owed, "MMIO enqueue and device side-effect totals match");
  std::printf("[W26_WCB_IO] accepted=%llu device_writes=%llu\n",
              static_cast<unsigned long long>(h.io_accepted),
              static_cast<unsigned long long>(h.device_writes));

  std::printf(
      "[W26_WCB_UNIT] PASS=%d errors=%llu checks=%llu cycles=%llu "
      "enq_ops=%llu line_drains=%llu beat_drains=%llu full_fwd=%llu "
      "partial_hazards=%llu ext_snoop_hits=%llu\n",
      (h.errors == 0) ? 1 : 0,
      static_cast<unsigned long long>(h.errors),
      static_cast<unsigned long long>(h.checks),
      static_cast<unsigned long long>(h.cycle),
      static_cast<unsigned long long>(h.total_enq_ops),
      static_cast<unsigned long long>(h.total_line_drains),
      static_cast<unsigned long long>(h.total_beat_drains),
      static_cast<unsigned long long>(h.total_full_fwd_hits),
      static_cast<unsigned long long>(h.total_partial_hazards),
      static_cast<unsigned long long>(h.total_ext_snoop_hits));

  return (h.errors == 0) ? 0 : 1;
}
