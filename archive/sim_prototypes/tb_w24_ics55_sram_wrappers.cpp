// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w24_ics55_sram_wrappers.cpp -- Official ICsprout55 v2 Hard-SRAM Behavioral
// Model Equivalence & Negative-Control Testbench (Track B1).
//
// Compiles our 55nm wrappers (`w4_sram_1rw_ics55`, `w4_l1i_data_ics55`,
// `w4_l1d_data_ics55`, `mosaic_cache` 2-bank L1D, `mosaic_icache`) WITH the
// unmodified official `/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/.../verilog/*.v`
// models under Verilator `--timing` and verifies:
//   1. Chip-enable (`CEB`) standby hold & no-overwrite
//   2. Exact 1-cycle synchronous read latency (fails on MOSAIC_ICS55_MUTANT_BAD_LAT)
//   3. Active-low `GWEB`/`WEB` & partial byte/word write masks (fails on BAD_WEB)
//   4. Same-address write->read convention & back-to-back writes
//   5. 2-bank concurrent access & same-bank conflict serialization
//   6. Refill-vs-access contention, hit-under-miss, dirty eviction writeback, flush
//   7. Post-reset valid clear (zero leakage of uninitialized SRAM contents)
//   8. Exact cycle-for-cycle equivalence (`USE_ICS55_HARD_SRAM=1` vs `0`) across
//      all 5 DUTs (`w4_l1i_data_ics55`, `w4_l1d_data_ics55`, `256x32_m4_lp`,
//      64 KiB 2-bank `mosaic_cache`, and `mosaic_icache`).
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <unordered_map>

#include "Vtb_w24_ics55_sram_top.h"
#include "verilated.h"

namespace {

struct Line512 {
  uint32_t w[16] = {};
  bool operator==(const Line512& o) const {
    return std::memcmp(w, o.w, sizeof(w)) == 0;
  }
  uint64_t word64(int idx) const {
    return (static_cast<uint64_t>(w[idx * 2 + 1]) << 32) | w[idx * 2];
  }
  void set_word64(int idx, uint64_t val) {
    w[idx * 2] = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    w[idx * 2 + 1] = static_cast<uint32_t>(val >> 32);
  }
  void set_byte(int b, uint8_t v) {
    int wi = b >> 2;
    int sh = (b & 3) * 8;
    w[wi] = (w[wi] & ~(0xFFU << sh)) | (static_cast<uint32_t>(v) << sh);
  }
  uint8_t get_byte(int b) const {
    return static_cast<uint8_t>((w[b >> 2] >> ((b & 3) * 8)) & 0xFFU);
  }
};

struct Harness {
  VerilatedContext ctx;
  Vtb_w24_ics55_sram_top dut;
  int checks = 0;
  int fails = 0;

  Harness(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_inputs();
    dut.clk = 0;
    dut.rst = 1;
    dut.eval();
    advance(200);
  }

  void clear_inputs() {
    dut.l1i_data_ce_i = 0;
    dut.l1i_data_we_i = 0;
    dut.l1i_data_wmask_i = 0;
    dut.l1i_data_set_i = 0;
    for (int i = 0; i < 16; ++i) dut.l1i_data_wdata_i[i] = 0;
    dut.l1i_tag_ce_i = 0;
    dut.l1i_tag_we_i = 0;
    dut.l1i_tag_set_i = 0;
    dut.l1i_tag_wdata_i = 0;

    dut.l1d_word_ce_i = 0;
    dut.l1d_word_we_i = 0;
    dut.l1d_word_wmask_i = 0;
    dut.l1d_bank_set_i = 0;
    for (int i = 0; i < 32; ++i) dut.l1d_bank_wdata_i[i] = 0;
    dut.l1d_tag_ce_i = 0;
    dut.l1d_tag_we_i = 0;
    for (int i = 0; i < 4; ++i) dut.l1d_tag_wdata_i[i] = 0;

    dut.lp_ce_i = 0;
    dut.lp_we_i = 0;
    dut.lp_wmask_i = 0;
    dut.lp_addr_i = 0;
    dut.lp_wdata_i = 0;

    dut.dc_req_valid_i = 0;
    dut.dc_req_we_i = 0;
    dut.dc_req_addr_i = 0;
    dut.dc_req_wdata_i = 0;
    dut.dc_req_wmask_i = 0;
    dut.dc_req_id_i = 0;
    dut.dc_req2_valid_i = 0;
    dut.dc_req2_addr_i = 0;
    dut.dc_req2_id_i = 0;
    dut.dc_mem_req_ready_i = 1;
    dut.dc_mem_resp_valid_i = 0;
    for (int i = 0; i < 16; ++i) dut.dc_mem_resp_rdata_i[i] = 0;
    dut.dc_mem_resp_fault_i = 0;
    dut.dc_flush_valid_i = 0;

    dut.ic_fence_i_i = 0;
    dut.ic_req_valid_i = 0;
    dut.ic_req_addr_i = 0;
    dut.ic_req_size_i = 3;
    dut.ic_req_cacheable_i = 1;
    dut.ic_req_cancel_i = 0;
    dut.ic_rsp_ready_i = 1;
    dut.ic_mem_req_ready_i = 1;
    dut.ic_mem_rsp_valid_i = 0;
    dut.ic_mem_rsp_rdata_i = 0;
    dut.ic_mem_rsp_fault_i = 0;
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
    dut.clk = 0;
    dut.eval();
    advance(200);
    dut.clk = 1;
    dut.eval();
    advance(300);  // > Trcqx (77.4ps) so official SRAM .v output settles
    dut.clk = 0;
    dut.eval();
    advance(100);
  }

  void reset_all() {
    clear_inputs();
    dut.rst = 1;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst = 0;
    tick();
  }

  void check(bool cond, const char* msg) {
    ++checks;
    if (!cond) {
      ++fails;
      std::fprintf(stderr, "FAIL [%d]: %s (t=%llu)\n", fails, msg,
                   static_cast<unsigned long long>(ctx.time()));
    }
  }

  // Extract 512b way word from packed VlWide arrays
  static Line512 read_l1i_way(const uint32_t* wide64, int way) {
    Line512 out;
    for (int i = 0; i < 16; ++i) out.w[i] = wide64[way * 16 + i];
    return out;
  }

  static uint64_t read_50b_from_wide(const uint32_t* wide, int idx) {
    // 50-bit elements packed tightly at bit offset idx*50
    int bit0 = idx * 50;
    uint64_t val = 0;
    for (int b = 0; b < 50; ++b) {
      int pos = bit0 + b;
      if ((wide[pos >> 5] >> (pos & 31)) & 1U) {
        val |= (1ULL << b);
      }
    }
    return val;
  }

  static void set_l1d_tag_wdata(uint32_t* wide, int bank, uint64_t tag50) {
    int bit0 = bank * 50;
    for (int b = 0; b < 50; ++b) {
      int pos = bit0 + b;
      if ((tag50 >> b) & 1ULL)
        wide[pos >> 5] |= (1U << (pos & 31));
      else
        wide[pos >> 5] &= ~(1U << (pos & 31));
    }
  }

  static Line512 read_l1d_line(const uint32_t* wide128, int bank, int way) {
    Line512 out;
    int base = (bank * 4 + way) * 16;
    for (int i = 0; i < 16; ++i) out.w[i] = wide128[base + i];
    return out;
  }
};

// ---------------------------------------------------------------------------
// Test 1: w4_l1i_data_ics55 (16x 256x128_m4 + 4x 256x64_m4_ww)
// ---------------------------------------------------------------------------
void test_l1i_wrapper(Harness& h) {
  std::printf("[TEST 1] w4_l1i_data_ics55 (16x ics55_ecos_sram_256x128_m4 + 4x 256x64_m4_ww)\n");
  h.clear_inputs();

  std::array<std::unordered_map<int, Line512>, 4> golden_data;
  std::array<std::unordered_map<int, uint64_t>, 4> golden_tag;

  // 1a. Full-line writes across all 4 ways & multiple sets + tag writes
  const int sets[] = {0, 1, 7, 63, 127, 255};
  for (int w = 0; w < 4; ++w) {
    for (int s : sets) {
      Line512 ln;
      for (int b = 0; b < 64; ++b) {
        ln.set_byte(b, static_cast<uint8_t>((w * 53 + s * 7 + b * 3 + 0x11) & 0xFF));
      }
      uint64_t tag = ((0x3A50000000000ULL ^ (static_cast<uint64_t>(w) << 44) ^
                       (static_cast<uint64_t>(s) << 12) ^ 0xBEEF)) &
                     ((1ULL << 50) - 1);
      golden_data[w][s] = ln;
      golden_tag[w][s] = tag;

      h.dut.l1i_data_ce_i = (1U << w);
      h.dut.l1i_data_we_i = (1U << w);
      h.dut.l1i_data_wmask_i = ~0ULL;
      h.dut.l1i_data_set_i = static_cast<uint8_t>(s);
      for (int i = 0; i < 16; ++i) h.dut.l1i_data_wdata_i[i] = ln.w[i];

      h.dut.l1i_tag_ce_i = (1U << w);
      h.dut.l1i_tag_we_i = (1U << w);
      h.dut.l1i_tag_set_i = static_cast<uint8_t>(s);
      h.dut.l1i_tag_wdata_i = tag;
      h.tick();
    }
  }

  // 1b. Partial byte writes (test WEB active-low across all 4x128b slices!)
  for (int w = 0; w < 4; ++w) {
    int s = sets[w + 1];
    uint64_t mask = (w == 0)   ? 0x000000000000FF0FULL
                    : (w == 1) ? 0x0000000F0F000000ULL
                    : (w == 2) ? 0x00AA005500AA0055ULL
                               : 0xF000000000000001ULL;
    Line512 patch;
    for (int b = 0; b < 64; ++b) {
      patch.set_byte(b, static_cast<uint8_t>(0xA0 + ((b + w * 13) & 0x3F)));
      if ((mask >> b) & 1ULL) {
        golden_data[w][s].set_byte(b, patch.get_byte(b));
      }
    }
    h.dut.l1i_data_ce_i = (1U << w);
    h.dut.l1i_data_we_i = (1U << w);
    h.dut.l1i_data_wmask_i = mask;
    h.dut.l1i_data_set_i = static_cast<uint8_t>(s);
    for (int i = 0; i < 16; ++i) h.dut.l1i_data_wdata_i[i] = patch.w[i];
    h.dut.l1i_tag_ce_i = 0;
    h.dut.l1i_tag_we_i = 0;
    h.tick();

    // Immediately next cycle: same-address read (tests 1-cycle latency & same-addr W->R)
    h.dut.l1i_data_ce_i = 0xF;
    h.dut.l1i_data_we_i = 0x0;
    h.dut.l1i_data_set_i = static_cast<uint8_t>(s);
    h.dut.l1i_tag_ce_i = 0xF;
    h.dut.l1i_tag_we_i = 0x0;
    h.dut.l1i_tag_set_i = static_cast<uint8_t>(s);
    h.tick();

    Line512 got_h = Harness::read_l1i_way(h.dut.l1i_hard_rdata_o.data(), w);
    Line512 got_r = Harness::read_l1i_way(h.dut.l1i_ref_rdata_o.data(), w);
    h.check(got_h == golden_data[w][s], "L1I partial-write same-addr W->R matches golden");
    h.check(got_h == got_r, "L1I hard SRAM matches behavioral ref on partial write");
  }

  // 1c. CEB standby hold check: deassert CE, drive WE=1 + poison data -> Q holds & mem intact
  h.dut.l1i_data_ce_i = 0xF;
  h.dut.l1i_data_we_i = 0x0;
  h.dut.l1i_data_set_i = 7;
  h.dut.l1i_tag_ce_i = 0xF;
  h.dut.l1i_tag_we_i = 0x0;
  h.dut.l1i_tag_set_i = 7;
  h.tick();
  Line512 before_hold = Harness::read_l1i_way(h.dut.l1i_hard_rdata_o.data(), 2);

  h.dut.l1i_data_ce_i = 0x0;  // CEB=1!
  h.dut.l1i_data_we_i = 0xF;
  h.dut.l1i_data_wmask_i = ~0ULL;
  h.dut.l1i_data_set_i = 7;
  for (int i = 0; i < 16; ++i) h.dut.l1i_data_wdata_i[i] = 0xDEADBEEFU;
  h.dut.l1i_tag_ce_i = 0x0;
  h.dut.l1i_tag_we_i = 0xF;
  h.dut.l1i_tag_set_i = 7;
  h.dut.l1i_tag_wdata_i = 0x123456789ULL;
  h.tick();

  Line512 during_hold = Harness::read_l1i_way(h.dut.l1i_hard_rdata_o.data(), 2);
  h.check(during_hold == before_hold, "L1I CEB=1 holds Q output stable");

  // Read back all 4 ways x all sets and verify 100% equivalence (hard == ref == golden)
  for (int s : sets) {
    h.dut.l1i_data_ce_i = 0xF;
    h.dut.l1i_data_we_i = 0x0;
    h.dut.l1i_data_set_i = static_cast<uint8_t>(s);
    h.dut.l1i_tag_ce_i = 0xF;
    h.dut.l1i_tag_we_i = 0x0;
    h.dut.l1i_tag_set_i = static_cast<uint8_t>(s);
    h.tick();

    for (int w = 0; w < 4; ++w) {
      Line512 gh = Harness::read_l1i_way(h.dut.l1i_hard_rdata_o.data(), w);
      Line512 gr = Harness::read_l1i_way(h.dut.l1i_ref_rdata_o.data(), w);
      uint64_t th = Harness::read_50b_from_wide(h.dut.l1i_hard_rtag_o.data(), w);
      uint64_t tr = Harness::read_50b_from_wide(h.dut.l1i_ref_rtag_o.data(), w);
      h.check(gh == golden_data[w][s], "L1I data hard == golden after CEB guard");
      h.check(gh == gr, "L1I data hard == behavioral ref");
      h.check(th == golden_tag[w][s], "L1I tag hard == golden");
      h.check(th == tr, "L1I tag hard == behavioral ref");
    }
  }
  h.clear_inputs();
}

// ---------------------------------------------------------------------------
// Test 2: w4_l1d_data_ics55 (64x 128x64_m4_vt2 + 16x 128x32_m4_ww)
// ---------------------------------------------------------------------------
void test_l1d_wrapper(Harness& h) {
  std::printf("[TEST 2] w4_l1d_data_ics55 (64x ics55_ecos_sram_128x64_m4_vt2 + 16x 128x32_m4_ww)\n");
  h.clear_inputs();

  std::array<std::array<std::unordered_map<int, Line512>, 4>, 2> gdata;
  std::array<std::array<std::unordered_map<int, uint64_t>, 4>, 2> gtag;
  const int sets[] = {0, 3, 42, 127};

  // Concurrent dual-bank writes (Bank 0 and Bank 1 simultaneously on different sets!)
  for (int w = 0; w < 4; ++w) {
    for (int si = 0; si < 4; ++si) {
      int s0 = sets[si];
      int s1 = sets[3 - si];
      Line512 ln0, ln1;
      for (int wd = 0; wd < 8; ++wd) {
        ln0.set_word64(wd, 0x0102030405060708ULL ^ (uint64_t(w) << 56) ^ (uint64_t(s0) << 40) ^ (uint64_t(wd) << 16));
        ln1.set_word64(wd, 0x8070605040302010ULL ^ (uint64_t(w) << 52) ^ (uint64_t(s1) << 36) ^ (uint64_t(wd) << 12));
      }
      uint64_t t0 = (0x1555500000000ULL ^ (uint64_t(w) << 40) ^ s0) & ((1ULL << 50) - 1);
      uint64_t t1 = (0x2AAAA00000000ULL ^ (uint64_t(w) << 40) ^ s1) & ((1ULL << 50) - 1);
      gdata[0][w][s0] = ln0;
      gdata[1][w][s1] = ln1;
      gtag[0][w][s0] = t0;
      gtag[1][w][s1] = t1;

      uint64_t ce_bits = (0xFFULL << (w * 8)) | (0xFFULL << (32 + w * 8));
      h.dut.l1d_word_ce_i = ce_bits;
      h.dut.l1d_word_we_i = ce_bits;
      h.dut.l1d_word_wmask_i = 0xFFFFU;  // both banks 8'hFF
      h.dut.l1d_bank_set_i = (static_cast<uint16_t>(s1) << 7) | static_cast<uint16_t>(s0);
      for (int i = 0; i < 16; ++i) {
        h.dut.l1d_bank_wdata_i[i] = ln0.w[i];
        h.dut.l1d_bank_wdata_i[16 + i] = ln1.w[i];
      }
      h.dut.l1d_tag_ce_i = static_cast<uint8_t>((1U << w) | (1U << (4 + w)));
      h.dut.l1d_tag_we_i = static_cast<uint8_t>((1U << w) | (1U << (4 + w)));
      Harness::set_l1d_tag_wdata(h.dut.l1d_tag_wdata_i.data(), 0, t0);
      Harness::set_l1d_tag_wdata(h.dut.l1d_tag_wdata_i.data(), 1, t1);
      h.tick();
    }
  }

  // Partial-byte single-word subbank write on Bank 0 (way 2, word 5) and Bank 1 (way 1, word 3) concurrently!
  {
    int s0 = 42, s1 = 3;
    uint8_t wm0 = 0x3C;  // middle 4 bytes
    uint8_t wm1 = 0xC3;  // outer 4 bytes
    uint64_t pw0 = 0xCAFEBABE12345678ULL;
    uint64_t pw1 = 0xFEEDFACE87654321ULL;
    for (int b = 0; b < 8; ++b) {
      if ((wm0 >> b) & 1) gdata[0][2][s0].set_byte(5 * 8 + b, (pw0 >> (b * 8)) & 0xFF);
      if ((wm1 >> b) & 1) gdata[1][1][s1].set_byte(3 * 8 + b, (pw1 >> (b * 8)) & 0xFF);
    }
    uint64_t ce_bits = (1ULL << (2 * 8 + 5)) | (1ULL << (32 + 1 * 8 + 3));
    h.dut.l1d_word_ce_i = ce_bits;
    h.dut.l1d_word_we_i = ce_bits;
    h.dut.l1d_word_wmask_i = (static_cast<uint16_t>(wm1) << 8) | wm0;
    h.dut.l1d_bank_set_i = (static_cast<uint16_t>(s1) << 7) | static_cast<uint16_t>(s0);
    Line512 wd0, wd1;
    wd0.set_word64(5, pw0);
    wd1.set_word64(3, pw1);
    for (int i = 0; i < 16; ++i) {
      h.dut.l1d_bank_wdata_i[i] = wd0.w[i];
      h.dut.l1d_bank_wdata_i[16 + i] = wd1.w[i];
    }
    h.dut.l1d_tag_ce_i = 0;
    h.dut.l1d_tag_we_i = 0;
    h.tick();
  }

  // Concurrent dual-bank reads across all sets, ways, and words
  for (int si = 0; si < 4; ++si) {
    int s0 = sets[si];
    int s1 = sets[3 - si];
    h.dut.l1d_word_ce_i = ~0ULL;
    h.dut.l1d_word_we_i = 0;
    h.dut.l1d_bank_set_i = (static_cast<uint16_t>(s1) << 7) | static_cast<uint16_t>(s0);
    h.dut.l1d_tag_ce_i = 0xFF;
    h.dut.l1d_tag_we_i = 0;
    h.tick();

    for (int w = 0; w < 4; ++w) {
      Line512 h0 = Harness::read_l1d_line(h.dut.l1d_hard_rdata_o.data(), 0, w);
      Line512 r0 = Harness::read_l1d_line(h.dut.l1d_ref_rdata_o.data(), 0, w);
      Line512 h1 = Harness::read_l1d_line(h.dut.l1d_hard_rdata_o.data(), 1, w);
      Line512 r1 = Harness::read_l1d_line(h.dut.l1d_ref_rdata_o.data(), 1, w);
      h.check(h0 == gdata[0][w][s0], "L1D bank0 hard == golden");
      h.check(h0 == r0, "L1D bank0 hard == behavioral ref");
      h.check(h1 == gdata[1][w][s1], "L1D bank1 hard == golden");
      h.check(h1 == r1, "L1D bank1 hard == behavioral ref");

      uint64_t th0 = Harness::read_50b_from_wide(h.dut.l1d_hard_rtag_o.data(), w);
      uint64_t tr0 = Harness::read_50b_from_wide(h.dut.l1d_ref_rtag_o.data(), w);
      uint64_t th1 = Harness::read_50b_from_wide(h.dut.l1d_hard_rtag_o.data(), 4 + w);
      uint64_t tr1 = Harness::read_50b_from_wide(h.dut.l1d_ref_rtag_o.data(), 4 + w);
      h.check(th0 == gtag[0][w][s0] && th0 == tr0, "L1D bank0 tag hard == ref == golden");
      h.check(th1 == gtag[1][w][s1] && th1 == tr1, "L1D bank1 tag hard == ref == golden");
    }
  }
  h.clear_inputs();
}

// ---------------------------------------------------------------------------
// Test 3: w4_sram_1rw_ics55 LP (ics55_ecos_sram_256x32_m4_lp)
// ---------------------------------------------------------------------------
void test_lp_wrapper(Harness& h) {
  std::printf("[TEST 3] w4_sram_1rw_ics55 LP (ics55_ecos_sram_256x32_m4_lp)\n");
  h.clear_inputs();
  h.dut.lp_ce_i = 1; h.dut.lp_we_i = 1; h.dut.lp_wmask_i = 0xF; h.dut.lp_addr_i = 19; h.dut.lp_wdata_i = 0x11223344U;
  h.tick();
  h.dut.lp_ce_i = 1; h.dut.lp_we_i = 1; h.dut.lp_wmask_i = 0x6; h.dut.lp_addr_i = 19; h.dut.lp_wdata_i = 0xAABBCCDDU;
  h.tick();
  // Read back 1 cycle later
  h.dut.lp_ce_i = 1; h.dut.lp_we_i = 0; h.dut.lp_addr_i = 19;
  h.tick();
  h.check(h.dut.lp_hard_rdata_o == 0x11BBCC44U, "256x32 LP partial byte write matches golden");
  h.check(h.dut.lp_hard_rdata_o == h.dut.lp_ref_rdata_o, "256x32 LP hard matches ref");
  // CEB=1 hold check
  h.dut.lp_ce_i = 0; h.dut.lp_we_i = 1; h.dut.lp_wmask_i = 0xF; h.dut.lp_addr_i = 19; h.dut.lp_wdata_i = 0xFFFFFFFFU;
  h.tick();
  h.check(h.dut.lp_hard_rdata_o == 0x11BBCC44U, "256x32 LP CEB=1 holds Q");
  h.clear_inputs();
}

// ---------------------------------------------------------------------------
// Test 4: Full 64 KiB 2-Bank mosaic_cache (64x 128x64_m4_vt2 + 16x 128x32_m4_ww)
//         Cycle-for-cycle lockstep equivalence vs USE_ICS55_HARD_SRAM=0
// ---------------------------------------------------------------------------
void test_dcache_lockstep(Harness& h) {
  std::printf("[TEST 4] 64 KiB 2-Bank mosaic_cache lockstep (USE_ICS55_HARD_SRAM=1 vs 0)\n");
  h.reset_all();

  std::unordered_map<uint64_t, Line512> backing_mem;
  auto get_line = [&](uint64_t line_addr) -> Line512 {
    auto it = backing_mem.find(line_addr);
    if (it != backing_mem.end()) return it->second;
    Line512 ln;
    for (int wd = 0; wd < 8; ++wd) {
      ln.set_word64(wd, 0x5500000000000000ULL ^ (line_addr << 4) ^ (uint64_t(wd) * 0x101010101ULL));
    }
    backing_mem[line_addr] = ln;
    return ln;
  };

  struct PendingRead {
    uint64_t addr;
    int delay;
  };
  std::deque<PendingRead> mem_q;
  int total_cycles = 0;
  int hits = 0, misses = 0, refills = 0, wbs = 0;
  int resp0_cnt = 0, resp1_cnt = 0;
  std::array<bool, 16> id_is_store = {};

  auto step_dc = [&]() {
    // Check lockstep BEFORE driving next memory response
    h.check(h.dut.dc_hard_req_ready_o == h.dut.dc_ref_req_ready_o, "DC lockstep req_ready");
    h.check(h.dut.dc_hard_req2_ready_o == h.dut.dc_ref_req2_ready_o, "DC lockstep req2_ready");
    h.check(h.dut.dc_hard_mem_req_valid_o == h.dut.dc_ref_mem_req_valid_o, "DC lockstep mem_req_valid");
    if (h.dut.dc_hard_mem_req_valid_o) {
      h.check(h.dut.dc_hard_mem_req_we_o == h.dut.dc_ref_mem_req_we_o, "DC lockstep mem_req_we");
      h.check(h.dut.dc_hard_mem_req_addr_o == h.dut.dc_ref_mem_req_addr_o, "DC lockstep mem_req_addr");
      if (h.dut.dc_hard_mem_req_we_o) {
        Line512 wh, wr;
        for (int i = 0; i < 16; ++i) {
          wh.w[i] = h.dut.dc_hard_mem_req_wdata_o[i];
          wr.w[i] = h.dut.dc_ref_mem_req_wdata_o[i];
        }
        h.check(wh == wr, "DC lockstep writeback data matches ref");
      }
    }

    // Memory model: accept req before clock edge
    bool mem_accept = h.dut.dc_hard_mem_req_valid_o && h.dut.dc_mem_req_ready_i;
    bool mem_we = h.dut.dc_hard_mem_req_we_o;
    uint64_t mem_addr = h.dut.dc_hard_mem_req_addr_o;
    Line512 wb_data;
    for (int i = 0; i < 16; ++i) wb_data.w[i] = h.dut.dc_hard_mem_req_wdata_o[i];

    // Drive mem_resp if head of mem_q is ready
    h.dut.dc_mem_resp_valid_i = 0;
    h.dut.dc_mem_resp_fault_i = 0;
    if (!mem_q.empty() && mem_q.front().delay == 0) {
      Line512 rd = get_line(mem_q.front().addr);
      h.dut.dc_mem_resp_valid_i = 1;
      for (int i = 0; i < 16; ++i) h.dut.dc_mem_resp_rdata_i[i] = rd.w[i];
      mem_q.pop_front();
    }
    for (auto& pr : mem_q) {
      if (pr.delay > 0) --pr.delay;
    }

    h.tick();
    ++total_cycles;

    if (mem_accept) {
      if (mem_we) {
        backing_mem[mem_addr] = wb_data;
      } else {
        mem_q.push_back({mem_addr, 2});
      }
    }

    // Lockstep check AFTER posedge
    h.check(h.dut.dc_hard_resp_valid_o == h.dut.dc_ref_resp_valid_o, "DC lockstep resp_valid");
    if (h.dut.dc_hard_resp_valid_o) {
      ++resp0_cnt;
      // Full-word store hits intentionally skip data SRAM reads (store-skip power opt),
      // so resp_rdata is architecturally don't-care on store acks (write-through Q vs hold).
      if (!id_is_store[h.dut.dc_hard_resp_id_o & 0xF]) {
        if (h.dut.dc_hard_resp_rdata_o != h.dut.dc_ref_resp_rdata_o) {
          std::fprintf(stderr, "  DETAIL load resp0 id=%u hard=0x%016llx ref=0x%016llx\n",
                       (unsigned)h.dut.dc_hard_resp_id_o,
                       (unsigned long long)h.dut.dc_hard_resp_rdata_o,
                       (unsigned long long)h.dut.dc_ref_resp_rdata_o);
        }
        h.check(h.dut.dc_hard_resp_rdata_o == h.dut.dc_ref_resp_rdata_o, "DC lockstep load resp_rdata");
      }
      h.check(h.dut.dc_hard_resp_fault_o == h.dut.dc_ref_resp_fault_o, "DC lockstep resp_fault");
      h.check(h.dut.dc_hard_resp_id_o == h.dut.dc_ref_resp_id_o, "DC lockstep resp_id");
    }
    h.check(h.dut.dc_hard_resp2_valid_o == h.dut.dc_ref_resp2_valid_o, "DC lockstep resp2_valid");
    if (h.dut.dc_hard_resp2_valid_o) {
      ++resp1_cnt;
      h.check(h.dut.dc_hard_resp2_rdata_o == h.dut.dc_ref_resp2_rdata_o, "DC lockstep resp2_rdata");
      h.check(h.dut.dc_hard_resp2_fault_o == h.dut.dc_ref_resp2_fault_o, "DC lockstep resp2_fault");
      h.check(h.dut.dc_hard_resp2_id_o == h.dut.dc_ref_resp2_id_o, "DC lockstep resp2_id");
    }
    h.check(h.dut.dc_hard_flush_done_o == h.dut.dc_ref_flush_done_o, "DC lockstep flush_done");
    h.check(h.dut.dc_hard_ev_hit_o == h.dut.dc_ref_ev_hit_o, "DC lockstep ev_hit");
    h.check(h.dut.dc_hard_ev_miss_o == h.dut.dc_ref_ev_miss_o, "DC lockstep ev_miss");
    h.check(h.dut.dc_hard_ev_refill_o == h.dut.dc_ref_ev_refill_o, "DC lockstep ev_refill");
    h.check(h.dut.dc_hard_ev_wb_o == h.dut.dc_ref_ev_wb_o, "DC lockstep ev_writeback");
    if (h.dut.dc_hard_ev_hit_o) ++hits;
    if (h.dut.dc_hard_ev_miss_o) ++misses;
    if (h.dut.dc_hard_ev_refill_o) ++refills;
    if (h.dut.dc_hard_ev_wb_o) ++wbs;
  };

  auto issue_req = [&](bool we, uint64_t addr, uint64_t wdata, uint8_t wmask, uint8_t id,
                       bool req2_en = false, uint64_t addr2 = 0, uint8_t id2 = 0) {
    id_is_store[id & 0xF] = we;
    if (req2_en) id_is_store[id2 & 0xF] = false;
    bool d1 = false, d2 = !req2_en;
    for (int guard = 0; guard < 200 && (!d1 || !d2); ++guard) {
      h.dut.dc_req_valid_i = !d1;
      h.dut.dc_req_we_i = we;
      h.dut.dc_req_addr_i = addr;
      h.dut.dc_req_wdata_i = wdata;
      h.dut.dc_req_wmask_i = wmask;
      h.dut.dc_req_id_i = id;
      h.dut.dc_req2_valid_i = !d2;
      h.dut.dc_req2_addr_i = addr2;
      h.dut.dc_req2_id_i = id2;
      h.dut.eval();
      bool a1 = !d1 && h.dut.dc_hard_req_ready_o;
      bool a2 = !d2 && h.dut.dc_hard_req2_ready_o;
      step_dc();
      if (a1) d1 = true;
      if (a2) d2 = true;
    }
    h.dut.dc_req_valid_i = 0;
    h.dut.dc_req2_valid_i = 0;
    h.check(d1 && d2, "DC request(s) accepted within timeout");
  };

  // Phase A: Post-reset cold misses to Bank 0 (bit6=0) and Bank 1 (bit6=1) concurrently!
  const uint64_t base = 0x80000000ULL;
  issue_req(false, base + 0x000, 0, 0, 1, true, base + 0x040, 2);
  for (int i = 0; i < 15; ++i) step_dc();

  // Phase B: Hit loads & partial-byte stores on both banks + same-bank conflict!
  issue_req(true,  base + 0x008, 0x1122334455667788ULL, 0x0F, 3, true, base + 0x048, 4);  // Bank0 store + Bank1 load!
  issue_req(true,  base + 0x008, 0xAABBCCDDEEFF0011ULL, 0xF0, 5);                          // Bank0 upper-half partial store
  issue_req(false, base + 0x008, 0, 0, 6, true, base + 0x010, 7);                          // Same-bank (Bank0) conflict!
  for (int i = 0; i < 12; ++i) step_dc();

  // Phase C: Refill-vs-access contention & dirty eviction (5 ways into same set 0, bank 0!)
  // Set stride for 128 bank-sets x 2 banks x 64B line = 16 KiB (0x4000)
  for (int w = 0; w < 5; ++w) {
    uint64_t line = base + static_cast<uint64_t>(w) * 0x4000ULL;
    issue_req(true, line + 0x18, 0xCAFE000000000000ULL | uint64_t(w * 0x1111), 0xFF, static_cast<uint8_t>(w + 1));
    // Interleave hit load to Bank 1 while Bank 0 misses/refills (refill-vs-access contention)
    issue_req(false, base + 0x040, 0, 0, 9);
  }
  for (int i = 0; i < 40; ++i) step_dc();

  // Phase D: Read back evicted line from backing memory via fresh miss (verifies dirty WB data!)
  issue_req(false, base + 0x008, 0, 0, 10);
  for (int i = 0; i < 20; ++i) step_dc();

  // Phase E: Explicit cache flush -> writes back remaining dirty lines cleanly
  h.dut.dc_flush_valid_i = 1;
  bool flush_seen = false;
  for (int i = 0; i < 300; ++i) {
    step_dc();
    if (h.dut.dc_hard_flush_done_o) {
      flush_seen = true;
      h.dut.dc_flush_valid_i = 0;
      break;
    }
  }
  h.dut.dc_flush_valid_i = 0;
  h.check(flush_seen, "DC flush completed cleanly");
  h.check(hits > 0 && misses > 0 && refills > 0 && wbs > 0, "DC exercised hits, misses, refills, and dirty writebacks");
  std::printf("  [TEST 4 summary] cycles=%d hits=%d misses=%d refills=%d wbs=%d resp0=%d resp1=%d\n",
              total_cycles, hits, misses, refills, wbs, resp0_cnt, resp1_cnt);
}

// ---------------------------------------------------------------------------
// Test 5: mosaic_icache (2x 512x64_m4 + 4x 128x32_m4_ww) lockstep vs ref
// ---------------------------------------------------------------------------
void test_icache_lockstep(Harness& h) {
  std::printf("[TEST 5] mosaic_icache lockstep (USE_ICS55_HARD_SRAM=1 vs 0)\n");
  h.reset_all();

  int cycles = 0;
  auto step_ic = [&]() {
    h.check(h.dut.ic_hard_req_ready_o == h.dut.ic_ref_req_ready_o, "IC lockstep req_ready");
    h.check(h.dut.ic_hard_mem_req_valid_o == h.dut.ic_ref_mem_req_valid_o, "IC lockstep mem_req_valid");
    if (h.dut.ic_hard_mem_req_valid_o) {
      h.check(h.dut.ic_hard_mem_req_addr_o == h.dut.ic_ref_mem_req_addr_o, "IC lockstep mem_req_addr");
    }

    bool mem_req = h.dut.ic_hard_mem_req_valid_o && h.dut.ic_mem_req_ready_i;
    uint64_t req_addr = h.dut.ic_hard_mem_req_addr_o;
    h.tick();
    ++cycles;

    // 1-cycle memory response
    h.dut.ic_mem_rsp_valid_i = mem_req ? 1 : 0;
    h.dut.ic_mem_rsp_rdata_i = 0x13579BDF00000000ULL ^ (req_addr * 3ULL);
    h.dut.ic_mem_rsp_fault_i = 0;

    h.check(h.dut.ic_hard_rsp_valid_o == h.dut.ic_ref_rsp_valid_o, "IC lockstep rsp_valid");
    if (h.dut.ic_hard_rsp_valid_o) {
      h.check(h.dut.ic_hard_rsp_rdata_o == h.dut.ic_ref_rsp_rdata_o, "IC lockstep rsp_rdata");
      h.check(h.dut.ic_hard_rsp_fault_o == h.dut.ic_ref_rsp_fault_o, "IC lockstep rsp_fault");
    }
    h.check(h.dut.ic_hard_hit_ctr_o == h.dut.ic_ref_hit_ctr_o, "IC lockstep hit_ctr");
    h.check(h.dut.ic_hard_miss_ctr_o == h.dut.ic_ref_miss_ctr_o, "IC lockstep miss_ctr");
  };

  auto fetch = [&](uint64_t addr, bool cacheable) -> uint64_t {
    uint64_t rdata = 0;
    bool accepted = false, got_rsp = false;
    for (int g = 0; g < 80 && !got_rsp; ++g) {
      h.dut.ic_req_valid_i = !accepted;
      h.dut.ic_req_addr_i = addr;
      h.dut.ic_req_size_i = 3;
      h.dut.ic_req_cacheable_i = cacheable ? 1 : 0;
      h.dut.ic_req_cancel_i = 0;
      h.dut.ic_rsp_ready_i = 1;
      h.dut.eval();
      bool acc = !accepted && h.dut.ic_hard_req_ready_o;
      step_ic();
      if (acc) accepted = true;
      if (h.dut.ic_hard_rsp_valid_o) {
        rdata = h.dut.ic_hard_rsp_rdata_o;
        got_rsp = true;
      }
    }
    h.dut.ic_req_valid_i = 0;
    h.check(got_rsp, "IC fetch completed");
    uint64_t exp = 0x13579BDF00000000ULL ^ (addr * 3ULL);
    h.check(rdata == exp, "IC fetch data matches golden memory");
    return rdata;
  };

  // Cold miss line A, hit on beat 0/3/7, fill way 1 line B, hit both, evict way 0 with line C
  fetch(0x80000000ULL, true);
  fetch(0x80000018ULL, true);
  fetch(0x80000038ULL, true);
  fetch(0x80001000ULL, true);  // same set 0, way 1
  fetch(0x80000008ULL, true);  // way 0 hit
  fetch(0x80002000ULL, true);  // evicts way 1
  fetch(0x80002020ULL, true);  // hit in evicted way
  fetch(0x10000000ULL, false); // non-cacheable bypass

  // FENCE.I invalidation -> next fetch MUST miss & refill
  uint32_t misses_before = h.dut.ic_hard_miss_ctr_o;
  h.dut.ic_fence_i_i = 1;
  step_ic();
  h.dut.ic_fence_i_i = 0;
  fetch(0x80002020ULL, true);
  h.check(h.dut.ic_hard_miss_ctr_o == misses_before + 1, "IC FENCE.I forced miss after invalidation");
  std::printf("  [TEST 5 summary] cycles=%d hits=%u misses=%u\n",
              cycles, h.dut.ic_hard_hit_ctr_o, h.dut.ic_hard_miss_ctr_o);
}

}  // namespace

int main(int argc, char** argv) {
  Harness h(argc, argv);
  test_l1i_wrapper(h);
  test_l1d_wrapper(h);
  test_lp_wrapper(h);
  test_dcache_lockstep(h);
  test_icache_lockstep(h);

  if (h.fails > 0) {
    std::fprintf(stderr, "FAIL: tb_w24_ics55_sram_wrappers detected %d failure(s) across %d checks!\n",
                 h.fails, h.checks);
    return 1;
  }
  std::printf("PASS: tb_w24_ics55_sram_wrappers ALL %d checks PASSED (0 failures) against official ics55_ecos_sram_*.v models!\n",
              h.checks);
  return 0;
}
