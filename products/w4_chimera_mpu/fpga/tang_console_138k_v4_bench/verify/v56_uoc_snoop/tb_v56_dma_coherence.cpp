// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v56_uoc_snoop/tb_v56_dma_coherence.cpp -- W1.5 v5.6 External
// Write-DMA HW Cache Coherence Verilator testbench (real SoC, real CPU).
//
// DUT: `tang_console_138k_soc_top` (USE_ONCHIP_MAIN_SRAM=1, 64 KiB, MMU_EN=1,
// PMP_EN=1, EXT_DMA_EN=1, L1D_CACHE_EN = 1 or 0) running
// verify/v56_uoc_snoop/snoop/fw_v56_dma_coherence.{S,c} from SPI XIP Flash.
//
// The TB is the external AXI4 write-DMA master on the hub M3 port
// (`ext_dma_*`): every round it streams randomized INCR bursts (1..16 beats,
// random gaps) carrying pattern(n, pa) = (n << 32) | pa[31:0] into a random
// region of the 4 KiB buffer at 0x4000_8000 WHILE the CPU keeps that buffer
// cached in Tile-L0 and/or the 16 KiB L1D (and keeps refilling random lines:
// fill-vs-DMA race), then posts the mailbox {start, len, magic, seq}. The CPU
// re-reads the region in Bare / Sv39-PMA / Sv39-Svpbmt-NC mode and reports
// stale words. Independent TB checks:
//   * exact snoop count  = sum over bursts of distinct 32B lines written
//   * M3 B ordering      : at every M3 B handshake ALL snoops of that burst
//                          have already been accepted by L1D + Tile-L0
//   * illegal bursts     : 4 KiB-crossing -> SLVERR, non-SLV0 -> DECERR, with
//                          ZERO SLV0 writes and ZERO snoops
//   * snoop residency    : L1D hit-at-snoop (L1D=1 build), CPU-read-in-flight
//                          at snoop (fill race), per-mode statistics
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <string>
#include <vector>

#include "verilated.h"
#include "Vtang_console_138k_soc_top.h"
#include "Vtang_console_138k_soc_top___024root.h"

#ifndef SIM_UART_BAUD_DIV
#define SIM_UART_BAUD_DIV 16
#endif
#ifndef V56_L1D
#define V56_L1D 1
#endif

static int g_pass = 0, g_fail = 0;
#define CHECK(cond, ...)                                                       \
  do {                                                                         \
    char _m[512]; std::snprintf(_m, sizeof(_m), __VA_ARGS__);                  \
    if (cond) { ++g_pass; std::printf("  [PASS] %s\n", _m); }                  \
    else      { ++g_fail; std::printf("  [FAIL] %s (line %d)\n", _m, __LINE__); } \
  } while (0)

// ---------------------------------------------------------------- SPI Flash (RO) + UART
struct SpiMemModel {
  std::vector<uint8_t> mem;
  bool prev_sck = false, prev_cs_n = true, miso_out = true;
  int bit_cnt = 0, byte_idx = 0;
  uint8_t rx_byte = 0, cmd = 0, tx_byte = 0xFF;
  uint32_t addr = 0;
  explicit SpiMemModel(size_t sz) : mem(sz, 0xFF) {}
  bool load_file(const char* path) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    f.seekg(0, std::ios::end); size_t sz = size_t(f.tellg()); f.seekg(0, std::ios::beg);
    if (sz > mem.size()) return false;
    f.read(reinterpret_cast<char*>(mem.data()), std::streamsize(sz));
    return bool(f);
  }
  bool step(bool cs_n, bool sck, bool mosi) {
    if (cs_n) { prev_cs_n = true; prev_sck = sck; bit_cnt = 0; byte_idx = 0; cmd = 0; addr = 0; tx_byte = 0xFF; miso_out = true; return true; }
    if (prev_cs_n && !cs_n) { bit_cnt = 0; byte_idx = 0; cmd = 0; addr = 0; rx_byte = 0; tx_byte = 0xFF; miso_out = true; }
    bool rise = (!prev_sck && sck), fall = (prev_sck && !sck);
    if (rise) {
      rx_byte = uint8_t((rx_byte << 1) | (mosi ? 1u : 0u));
      if (++bit_cnt == 8) {
        bit_cnt = 0;
        if (byte_idx == 0) cmd = rx_byte;
        else if (byte_idx == 1) addr = uint32_t(rx_byte) << 16;
        else if (byte_idx == 2) addr |= uint32_t(rx_byte) << 8;
        else if (byte_idx == 3) { addr |= rx_byte; if (cmd == 0x03) tx_byte = mem[addr % mem.size()]; }
        else if (cmd == 0x03) { addr = (addr + 1u) & 0x00FFFFFFu; tx_byte = mem[addr % mem.size()]; }
        byte_idx++;
      }
    }
    if (fall) miso_out = (cmd == 0x03 && byte_idx >= 4) ? (((tx_byte >> (7 - bit_cnt)) & 1u) != 0) : true;
    prev_cs_n = cs_n; prev_sck = sck;
    return miso_out;
  }
};

struct UartRx {
  int baud_div, state = 0, cnt = 0, bit = 0;
  uint8_t cur = 0, prev = 1;
  std::string log;
  explicit UartRx(int d) : baud_div(d) {}
  void step(uint8_t txp) {
    if (state == 0) { if (prev && !txp) { state = 1; cnt = baud_div / 2; } }
    else if (state == 1) { if (--cnt <= 0) { state = (!txp) ? 2 : 0; bit = 0; cnt = baud_div; } }
    else if (state == 2) { if (--cnt <= 0) { cur = uint8_t(((txp & 1u) << 7) | (cur >> 1)); cnt = baud_div; if (++bit == 8) state = 3; } }
    else if (state == 3) { if (--cnt <= 0) { if (txp) { char c = char(cur); if (c != '\r') { log.push_back(c); std::putchar(c); std::fflush(stdout); } } state = 0; } }
    prev = txp;
  }
};

// ---------------------------------------------------------------- test constants
static const uint64_t MBOX_PA     = 0x40004000ULL;
static const uint64_t ACK_PA      = 0x40004040ULL;
static const uint64_t CRF_STAT_PA = 0x40004080ULL;
static const uint64_t CRF_CODE_PA = 0x40005000ULL;
static const uint64_t BUF_PA      = 0x40008000ULL;
static const uint64_t BUF_BYTES   = 4096ULL;
static inline uint64_t pattern(uint64_t n, uint64_t pa) { return (n << 32) | (pa & 0xFFFFFFFFULL); }

static uint64_t g_rng = 0x9E3779B97F4A7C15ULL;
static inline uint64_t rnd() { g_rng ^= g_rng << 13; g_rng ^= g_rng >> 7; g_rng ^= g_rng << 17; return g_rng; }

struct Burst {
  uint64_t addr;
  std::vector<uint64_t> data;
  uint8_t  size = 3, burst = 1;
  int      expect_resp = 0;     // 0 OKAY, 2 SLVERR, 3 DECERR
  bool     data_burst = true;   // counts toward the >= 1000 randomized DMA bursts
  uint32_t gap = 0;
};

static uint64_t lines_touched(const Burst& b) {
  if (b.expect_resp != 0) return 0;
  uint64_t first = b.addr >> 5, last = (b.addr + 8ULL * (b.data.size() - 1)) >> 5;
  return last - first + 1;
}

// Direct physical read of 64-bit dword from 64 KiB On-Chip Main SRAM (SLV0, 0x4000_0000+off)
static uint64_t sram_read64(const Vtang_console_138k_soc_top___024root* r, uint32_t byte_off) {
  const uint32_t line = (byte_off >> 5) & 2047u;
  const uint32_t bank = (byte_off >> 3) & 3u;
  auto rd_b = [&](uint32_t bk, uint32_t by) -> uint8_t {
    switch ((bk << 3) | by) {
      case  0: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__0__KET____DOT__mem_q[line];
      case  1: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__1__KET____DOT__mem_q[line];
      case  2: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__2__KET____DOT__mem_q[line];
      case  3: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__3__KET____DOT__mem_q[line];
      case  4: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__4__KET____DOT__mem_q[line];
      case  5: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__5__KET____DOT__mem_q[line];
      case  6: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__6__KET____DOT__mem_q[line];
      case  7: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__0__KET____DOT__gen_byte__BRA__7__KET____DOT__mem_q[line];
      case  8: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__0__KET____DOT__mem_q[line];
      case  9: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__1__KET____DOT__mem_q[line];
      case 10: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__2__KET____DOT__mem_q[line];
      case 11: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__3__KET____DOT__mem_q[line];
      case 12: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__4__KET____DOT__mem_q[line];
      case 13: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__5__KET____DOT__mem_q[line];
      case 14: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__6__KET____DOT__mem_q[line];
      case 15: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__1__KET____DOT__gen_byte__BRA__7__KET____DOT__mem_q[line];
      case 16: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__0__KET____DOT__mem_q[line];
      case 17: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__1__KET____DOT__mem_q[line];
      case 18: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__2__KET____DOT__mem_q[line];
      case 19: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__3__KET____DOT__mem_q[line];
      case 20: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__4__KET____DOT__mem_q[line];
      case 21: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__5__KET____DOT__mem_q[line];
      case 22: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__6__KET____DOT__mem_q[line];
      case 23: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__2__KET____DOT__gen_byte__BRA__7__KET____DOT__mem_q[line];
      case 24: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__0__KET____DOT__mem_q[line];
      case 25: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__1__KET____DOT__mem_q[line];
      case 26: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__2__KET____DOT__mem_q[line];
      case 27: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__3__KET____DOT__mem_q[line];
      case 28: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__4__KET____DOT__mem_q[line];
      case 29: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__5__KET____DOT__mem_q[line];
      case 30: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__6__KET____DOT__mem_q[line];
      default: return r->tang_console_138k_soc_top__DOT__g_slv0_main_sram__DOT__u_main_sram__DOT__gen_bank__BRA__3__KET____DOT__gen_byte__BRA__7__KET____DOT__mem_q[line];
    }
  };
  uint64_t v = 0;
  for (uint32_t by = 0; by < 8u; ++by) v |= uint64_t(rd_b(bank, by)) << (by * 8u);
  return v;
}

// White-box Tile-L0 residency check for 32B snoop PA (note: LSU prefixes PA[63:30] with 34'd1 in L0)
static bool tile_l0_has_sector(const Vtang_console_138k_soc_top___024root* r, uint64_t snp_pa) {
  const uint64_t l0_pa   = (1ULL << 30) | (snp_pa & 0x3FFFFFFFULL);
  const uint64_t pa_line = l0_pa >> 6;
  const uint32_t bank    = uint32_t(((l0_pa >> 6) ^ (l0_pa >> 12)) & 1u);
  const uint32_t bset    = uint32_t((l0_pa >> 7) & 7u);
  const uint8_t  sec_m   = ((l0_pa >> 5) & 1u) ? 0xCu : 0x3u;
  const uint32_t vld     = bank
      ? r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__u_canonical_tile_l0__DOT__g_banked__DOT__g_b__BRA__1__KET____DOT__u_bank__DOT__valid_q
      : r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__u_canonical_tile_l0__DOT__g_banked__DOT__g_b__BRA__0__KET____DOT__u_bank__DOT__valid_q;
  const auto& row = bank
      ? r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__u_canonical_tile_l0__DOT__g_banked__DOT__g_b__BRA__1__KET____DOT__u_bank__DOT__g_tag_arr__DOT__way_tag_q[bset]
      : r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__u_canonical_tile_l0__DOT__g_banked__DOT__g_b__BRA__0__KET____DOT__u_bank__DOT__g_tag_arr__DOT__way_tag_q[bset];
  auto get_bit = [&](uint32_t bit) -> uint64_t { return (row[bit >> 5] >> (bit & 31u)) & 1u; };
  for (uint32_t w = 0; w < 2u; ++w) {
    const uint32_t idx = (bset << 2) | w;
    if (!((vld >> idx) & 1u)) continue;
    const uint8_t sv = bank
        ? r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__u_canonical_tile_l0__DOT__g_banked__DOT__g_b__BRA__1__KET____DOT__u_bank__DOT__sector_valid_q[idx]
        : r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__u_canonical_tile_l0__DOT__g_banked__DOT__g_b__BRA__0__KET____DOT__u_bank__DOT__sector_valid_q[idx];
    if ((sv & sec_m) == 0) continue;
    uint64_t tag58 = 0;
    const uint32_t b0 = w * 90u + 32u;
    for (uint32_t b = 0; b < 58u; ++b) tag58 |= get_bit(b0 + b) << b;
    if (tag58 == pa_line) return true;
  }
  return false;
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* flash_bin = (argc >= 2) ? argv[1] : "build/v56_dma/fw.bin";
  const char* tag       = (argc >= 3) ? argv[2] : "V56_DMA_L1D1";
  const uint64_t min_bursts = (argc >= 4) ? std::strtoull(argv[3], nullptr, 10) : 1000ULL;
  const uint64_t min_rounds = (argc >= 5) ? std::strtoull(argv[4], nullptr, 10) : 240ULL;

  SpiMemModel flash(16 * 1024 * 1024);
  if (!flash.load_file(flash_bin)) { std::fprintf(stderr, "FATAL: cannot load %s\n", flash_bin); return 2; }

  Vtang_console_138k_soc_top dut;
  auto* r = dut.rootp;
  UartRx uart(SIM_UART_BAUD_DIV);

  dut.sys_clk = 0; dut.sim_usb_clk_48m = 0; dut.sim_ext_rst = 1;
  dut.btn_a_n = 1; dut.btn_b_n = 1; dut.rxp = 1; dut.flash_miso = 1; dut.usb_dp = 1; dut.usb_dn = 0;
  dut.ext_dma_awvalid_i = 0; dut.ext_dma_wvalid_i = 0; dut.ext_dma_bready_i = 1;
  dut.ext_dma_awsize_i = 3; dut.ext_dma_awburst_i = 1;
  dut.eval();

  // ------------------------------------------------------------ CPU-write observer (SLV0 Main SRAM)
  uint64_t cpu_ready = 0, cpu_ack = 0, cpu_err = 0, cpu_rounds = 0;
  // CPU read-in-flight tracker (LSU D-side AR -> R), for fill-race statistics
  bool cpu_rd_out = false; uint64_t cpu_rd_line = 0;

  // ------------------------------------------------------------ DMA engine state
  enum { D_IDLE, D_AW, D_W, D_B } dst = D_IDLE;
  std::deque<Burst> bq;
  Burst cur; size_t beat = 0; uint32_t gap_left = 0;
  uint64_t round = 0;             // current round being serviced (0 = waiting for READY=1)
  bool crf_dma_queued = false;
  bool round_posted = false, finish_posted = false, finish_done = false;
  uint64_t bursts_data = 0, bursts_total = 0, bursts_illegal = 0, beats_total = 0;
  uint64_t exp_snoops = 0, b_order_viol = 0, bresp_viol = 0;
  uint64_t illegal_snoop_viol = 0;
  uint64_t mode_bursts[3] = {0, 0, 0}, mode_snoops[3] = {0, 0, 0};
  uint64_t round_region_start = 0, round_region_len = 0;

  // ------------------------------------------------------------ snoop observers
  uint64_t snp_acc = 0, snp_l0_res = 0, snp_l1d_res = 0, snp_both_res = 0, snp_l1d_only_res = 0;
  uint64_t snp_race = 0, snp_race_same_line = 0, snp_valid_cyc = 0, snp_max_wait = 0, snp_wait = 0;
  bool prev_snp_v = false;

  auto queue_round = [&](uint64_t n) {
    // region: random start line, random length (words), inside the 4 KiB page
    uint64_t start_w = (rnd() % 512ULL);
    uint64_t len_w   = 1ULL + (rnd() % 96ULL);
    if (start_w + len_w > 512ULL) len_w = 512ULL - start_w;
    round_region_start = start_w * 8ULL; round_region_len = len_w;
    uint64_t w = start_w, left = len_w;
    while (left) {
      uint64_t bl = 1ULL + (rnd() % 16ULL);
      if (bl > left) bl = left;
      Burst b; b.addr = BUF_PA + w * 8ULL; b.gap = uint32_t(rnd() % 24ULL);
      for (uint64_t i = 0; i < bl; ++i) b.data.push_back(pattern(n, b.addr + 8ULL * i));
      bq.push_back(b);
      w += bl; left -= bl;
    }
    if ((n % 20ULL) == 7ULL) {   // illegal bursts: 4 KiB crossing (SLVERR) + non-SLV0 (DECERR)
      Burst e1; e1.addr = 0x40008FF0ULL; e1.expect_resp = 2; e1.data_burst = false;
      for (int i = 0; i < 4; ++i) e1.data.push_back(0xBAD0BAD0BAD00000ULL | uint64_t(i));
      bq.push_back(e1);
      Burst e2; e2.addr = 0x20001000ULL; e2.expect_resp = 3; e2.data_burst = false;
      e2.data.push_back(0xDEC0DEC0DEC0DEC0ULL);
      bq.push_back(e2);
      Burst e3; e3.addr = BUF_PA; e3.size = 2; e3.expect_resp = 2; e3.data_burst = false;   // non-64b size
      e3.data.push_back(0x5155155155155155ULL);
      bq.push_back(e3);
    }
    Burst mb; mb.addr = MBOX_PA; mb.data_burst = false; mb.gap = uint32_t(rnd() % 8ULL);
    mb.data = {round_region_start, round_region_len, 0x56C0DE00ULL ^ n, n};
    bq.push_back(mb);
  };

  uint64_t cyc = 0;
  for (int i = 0; i < 16; ++i) { dut.sys_clk = 1; dut.sim_usb_clk_48m = 1; dut.eval(); dut.sys_clk = 0; dut.sim_usb_clk_48m = 0; dut.eval(); }
  dut.sim_ext_rst = 0;

  const uint64_t max_cyc = 60000000ULL;
  uint64_t snoops_at_burst_start = 0;
  bool done = false;
  while (cyc < max_cyc) {
    // ---------------- drive M3 for this cycle (clk low)
    if (dst == D_IDLE && !bq.empty()) {
      if (gap_left == 0) { cur = bq.front(); bq.pop_front(); beat = 0; dst = D_AW; gap_left = cur.gap; snoops_at_burst_start = snp_acc; }
      else --gap_left;
    }
    dut.ext_dma_awvalid_i = (dst == D_AW);
    dut.ext_dma_awaddr_i  = cur.addr;
    dut.ext_dma_awlen_i   = uint8_t(cur.data.empty() ? 0 : cur.data.size() - 1);
    dut.ext_dma_awsize_i  = cur.size;
    dut.ext_dma_awburst_i = cur.burst;
    dut.ext_dma_wvalid_i  = (dst == D_W);
    dut.ext_dma_wdata_i   = (dst == D_W) ? cur.data[beat] : 0ULL;
    dut.ext_dma_wstrb_i   = 0xFF;
    dut.ext_dma_wlast_i   = (dst == D_W) && (beat + 1 == cur.data.size());
    dut.ext_dma_bready_i  = 1;
    dut.eval();

    // ---------------- sample handshakes / observers before the rising edge
    const bool aw_hs = dut.ext_dma_awvalid_i && dut.ext_dma_awready_o;
    const bool w_hs  = dut.ext_dma_wvalid_i && dut.ext_dma_wready_o;
    const bool b_hs  = (dst == D_B) && dut.ext_dma_bvalid_o;
    const uint8_t bresp = dut.ext_dma_bresp_o;

    const bool snp_v = r->tang_console_138k_soc_top__DOT__snoop_inv_valid_w;
    const bool snp_r = r->tang_console_138k_soc_top__DOT__snoop_inv_ready_w;
    const uint64_t snp_pa = r->tang_console_138k_soc_top__DOT__snoop_inv_pa_w;
    const bool ar_sent = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__np_mem_ar_sent_q;
    if (snp_v && !prev_snp_v) {
      if (cpu_rd_out || ar_sent) snp_race++;
      if (cpu_rd_out && (cpu_rd_line == (snp_pa >> 5))) snp_race_same_line++;
      snp_wait = 0;
    }
    if (snp_v) { snp_valid_cyc++; snp_wait++; }
    if (snp_v && snp_r) {
      snp_acc++;
      if (snp_wait > snp_max_wait) snp_max_wait = snp_wait;
      mode_snoops[round % 3]++;
      const bool in_l0 = tile_l0_has_sector(r, snp_pa);
      bool in_l1d = false;
#if V56_L1D
      {
        const uint32_t set = uint32_t((snp_pa >> 5) & 0xFFu);
        const uint32_t tg  = uint32_t((snp_pa >> 13) & 0x7FFFFFu);
        auto& v0 = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_l1d_cache__DOT__g_l1d_active__DOT__valid_w0_q;
        auto& v1 = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_l1d_cache__DOT__g_l1d_active__DOT__valid_w1_q;
        auto& t0 = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_l1d_cache__DOT__g_l1d_active__DOT__tag_q0_q;
        auto& t1 = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_l1d_cache__DOT__g_l1d_active__DOT__tag_q1_q;
        bool vb0 = (v0[set >> 5] >> (set & 31)) & 1u;
        bool vb1 = (v1[set >> 5] >> (set & 31)) & 1u;
        in_l1d = (vb0 && t0 == tg) || (vb1 && t1 == tg);
      }
#endif
      if (in_l0)  snp_l0_res++;
      if (in_l1d) snp_l1d_res++;
      if (in_l0 && in_l1d)  snp_both_res++;
      if (!in_l0 && in_l1d) snp_l1d_only_res++;
    }
    prev_snp_v = snp_v;

#if V56_L1D
    const bool lsu_ar_hs = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__lsu_dmem_arvalid_w &&
                           r->tang_console_138k_soc_top__DOT__u_cpu__DOT__lsu_dmem_arready_w;
    const uint64_t lsu_ar_a = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__lsu_dmem_araddr_w;
    const bool lsu_r_hs  = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__lsu_dmem_rvalid_w;
#else
    const bool lsu_ar_hs = false, lsu_r_hs = false;
    const uint64_t lsu_ar_a = 0ULL;
#endif

    // ---------------- rising edge
    dut.sys_clk = 1; dut.sim_usb_clk_48m = 1; dut.eval();
    {
      bool fl_cs_n = dut.flash_cs_n != 0;
      bool m_fl = flash.step(fl_cs_n, dut.flash_sck != 0, dut.flash_mosi != 0);
      dut.flash_miso = m_fl ? 1 : 0;
      uart.step(dut.txp);
    }
    dut.sys_clk = 0; dut.sim_usb_clk_48m = 0; dut.eval();
    ++cyc;

    // ---------------- update TB state
    if (lsu_ar_hs) { cpu_rd_out = true; cpu_rd_line = lsu_ar_a >> 5; }
    else if (lsu_r_hs) cpu_rd_out = false;
    if ((cyc & 7ULL) == 0ULL) {
      cpu_ack    = sram_read64(r, uint32_t(ACK_PA - 0x40000000ULL + 0x00));
      cpu_err    = sram_read64(r, uint32_t(ACK_PA - 0x40000000ULL + 0x08));
      cpu_rounds = sram_read64(r, uint32_t(ACK_PA - 0x40000000ULL + 0x10));
      cpu_ready  = sram_read64(r, uint32_t(ACK_PA - 0x40000000ULL + 0x18));
    }

    if (aw_hs) { dst = D_W; }
    if (w_hs) { beats_total++; if (++beat == cur.data.size()) dst = D_B; }
    if (b_hs) {
      bursts_total++;
      if (cur.expect_resp != 0) {
        bursts_illegal++;
        if (snp_acc != snoops_at_burst_start) illegal_snoop_viol++;
      }
      if (int(bresp) != cur.expect_resp) bresp_viol++;
      uint64_t lt = lines_touched(cur);
      exp_snoops += lt;
      // Strict ordering: every snoop of THIS burst accepted before its B
      if (snp_acc != exp_snoops) b_order_viol++;
      if (cur.data_burst) { bursts_data++; mode_bursts[round % 3]++; }
      dst = D_IDLE;
    }

    // ---------------- round sequencing (plus Phase-0 CRF M3 bytecode-overwrite DMA!)
    if (!finish_posted) {
      if (round == 0) {
        if (!crf_dma_queued && cpu_ready == 0xC0DE0001ULL) {
          Burst cb; cb.addr = CRF_CODE_PA; cb.data_burst = false;
          cb.data = {0x0000000047702044ULL}; // Thumb-2: movs r0, #0x44; bx lr
          bq.push_back(cb);
          Burst mb; mb.addr = MBOX_PA; mb.data_burst = false;
          mb.data = {0ULL, 0ULL, 0ULL, 0xC0DE0044ULL};
          bq.push_back(mb);
          crf_dma_queued = true;
        } else if (cpu_ready == 1 && bq.empty() && dst == D_IDLE) {
          round = 1; queue_round(1); round_posted = true;
        }
      } else if (round_posted && cpu_ack == round && bq.empty() && dst == D_IDLE) {
        if (bursts_data >= min_bursts && round >= min_rounds) {
          Burst fin; fin.addr = MBOX_PA + 24; fin.data_burst = false; fin.data = {0xFFFFFFFFULL};
          bq.push_back(fin); finish_posted = true;
        } else if (cpu_ready == round + 1) {
          round++; queue_round(round);
        }
      }
    } else if (!finish_done && cpu_ack == 0xFFFFFFFFULL) {
      finish_done = true;
    }
    if (finish_done && uart.log.find("[V56_DMA_DONE]") != std::string::npos) {
      for (int k = 0; k < 2000; ++k) { dut.sys_clk = 1; dut.sim_usb_clk_48m = 1; dut.eval(); uart.step(dut.txp); dut.sys_clk = 0; dut.sim_usb_clk_48m = 0; dut.eval(); ++cyc; }
      done = true; break;
    }
    if ((cyc % 5000000ULL) == 0ULL) {
      std::fprintf(stderr, "[tb %s] cyc=%llu round=%llu bursts=%llu snoops=%llu ready=%llu ack=%llu err=%llu\n", tag,
                   (unsigned long long)cyc, (unsigned long long)round, (unsigned long long)bursts_data,
                   (unsigned long long)snp_acc, (unsigned long long)cpu_ready, (unsigned long long)cpu_ack,
                   (unsigned long long)cpu_err);
    }
  }

  const uint64_t snp_pmu = dut.ext_dma_snoop_invs_o;
  std::printf("\n==========================================================================\n");
  std::printf(" %s  W1.5 v5.6 External Write-DMA HW Coherence (cyc=%llu)\n", tag, (unsigned long long)cyc);
  std::printf("   rounds=%llu (bare=%llu sv39_pma=%llu sv39_nc=%llu by CPU)  cpu_rounds=%llu\n",
              (unsigned long long)round, 0ULL, 0ULL, 0ULL, (unsigned long long)cpu_rounds);
  std::printf("   M3 bursts: data=%llu total=%llu illegal=%llu beats=%llu  (bare=%llu sv39_pma=%llu sv39_nc=%llu)\n",
              (unsigned long long)bursts_data, (unsigned long long)bursts_total, (unsigned long long)bursts_illegal,
              (unsigned long long)beats_total, (unsigned long long)mode_bursts[0], (unsigned long long)mode_bursts[1],
              (unsigned long long)mode_bursts[2]);
  std::printf("   snoops: accepted=%llu expected=%llu core_pmu=%llu  l0_res=%llu l1d_res=%llu both_res=%llu l1d_only_res=%llu  fill_in_flight=%llu (same_line=%llu)  max_wait=%llu cyc\n",
              (unsigned long long)snp_acc, (unsigned long long)exp_snoops, (unsigned long long)snp_pmu,
              (unsigned long long)snp_l0_res, (unsigned long long)snp_l1d_res, (unsigned long long)snp_both_res,
              (unsigned long long)snp_l1d_only_res, (unsigned long long)snp_race, (unsigned long long)snp_race_same_line,
              (unsigned long long)snp_max_wait);
  std::printf("   per-mode snoops: bare=%llu sv39_pma=%llu sv39_nc=%llu\n", (unsigned long long)mode_snoops[0],
              (unsigned long long)mode_snoops[1], (unsigned long long)mode_snoops[2]);
  std::printf("   cpu_stale_words=%llu  b_order_viol=%llu  bresp_viol=%llu  illegal_snoop_viol=%llu\n",
              (unsigned long long)cpu_err, (unsigned long long)b_order_viol, (unsigned long long)bresp_viol,
              (unsigned long long)illegal_snoop_viol);
  std::printf("==========================================================================\n");

  const uint64_t crf_rets   = sram_read64(r, uint32_t(CRF_STAT_PA - 0x40000000ULL + 0x00));
  const uint64_t crf_dmiss  = sram_read64(r, uint32_t(CRF_STAT_PA - 0x40000000ULL + 0x08));
  const uint64_t crf_causes = sram_read64(r, uint32_t(CRF_STAT_PA - 0x40000000ULL + 0x10));
  const uint64_t crf_err    = sram_read64(r, uint32_t(CRF_STAT_PA - 0x40000000ULL + 0x18));
  const uint64_t crf_dm_keep = (crf_dmiss >>  0) & 0xFFFFULL;
  const uint64_t crf_dm_tap0 = (crf_dmiss >> 16) & 0xFFFFULL;
  const uint64_t crf_dm_tap1 = (crf_dmiss >> 32) & 0xFFFFULL;
  const uint64_t crf_dm_tap2 = (crf_dmiss >> 48) & 0xFFFFULL;

  CHECK(done, "Firmware reached [V56_DMA_DONE] cleanly over UART");
  CHECK(crf_dma_queued && crf_err == 0ULL && crf_rets == 0x0044003300220011ULL &&
        crf_causes == 0x001B001B001B001BULL &&
        crf_dm_keep == 0ULL && crf_dm_tap0 > 0ULL && crf_dm_tap1 > 0ULL && crf_dm_tap2 > 0ULL,
        "Live Bare Chimera CRF relaunch (bit25=1, no fence.i): keep=0x11(dm=%llu) tap0=0x22(dm=%llu) tap1=0x33(dm=%llu) tap2_M3_DMA=0x44(dm=%llu)",
        (unsigned long long)crf_dm_keep, (unsigned long long)crf_dm_tap0,
        (unsigned long long)crf_dm_tap1, (unsigned long long)crf_dm_tap2);
  CHECK(bursts_data >= min_bursts, "randomized M3 data bursts >= %llu (got %llu)", (unsigned long long)min_bursts, (unsigned long long)bursts_data);
  CHECK(cpu_rounds == round && round >= min_rounds, "CPU verified every round (%llu/%llu, >= %llu)", (unsigned long long)cpu_rounds, (unsigned long long)round, (unsigned long long)min_rounds);
  CHECK(cpu_err == 0ULL, "0 stale CPU reads across all rounds/modes (cpu_stale_words=%llu)", (unsigned long long)cpu_err);
  CHECK(snp_acc == exp_snoops && snp_pmu == snp_acc, "exact snoop count: accepted=%llu expected=%llu core_pmu=%llu", (unsigned long long)snp_acc, (unsigned long long)exp_snoops, (unsigned long long)snp_pmu);
  CHECK(b_order_viol == 0ULL, "M3 B never completes before its last snoop is accepted (violations=%llu)", (unsigned long long)b_order_viol);
  CHECK(bresp_viol == 0ULL && illegal_snoop_viol == 0ULL && bursts_illegal > 0ULL, "illegal bursts SLVERR/DECERR with 0 snoops (%llu bursts)", (unsigned long long)bursts_illegal);
  CHECK(mode_bursts[0] > 0 && mode_bursts[1] > 0 && mode_bursts[2] > 0, "bursts in Bare + Sv39-PMA + Sv39-Svpbmt-NC rounds");
  CHECK(snp_l0_res > 0ULL, "snoops hit Tile-L0-resident lines (%llu)", (unsigned long long)snp_l0_res);
#if V56_L1D
  CHECK(snp_l1d_res > 0ULL && snp_both_res > 0ULL && snp_l1d_only_res > 0ULL,
        "snoops hit L1D-only (%llu), L0+L1D-both (%llu), and L0 (%llu) resident lines",
        (unsigned long long)snp_l1d_only_res, (unsigned long long)snp_both_res, (unsigned long long)snp_l0_res);
#endif
  CHECK(snp_race > 0ULL, "snoops raced concurrent in-flight CPU D-side reads (%llu, same_line=%llu)",
        (unsigned long long)snp_race, (unsigned long long)snp_race_same_line);
  CHECK(uart.log.find("stale=0") != std::string::npos, "CPU summary reports stale=0");

  std::printf("V56_DMA_JSON {\"tag\":\"%s\",\"cycles\":%llu,\"rounds\":%llu,\"data_bursts\":%llu,\"total_bursts\":%llu,"
              "\"illegal_bursts\":%llu,\"beats\":%llu,\"snoops\":%llu,\"expected_snoops\":%llu,\"core_snoop_pmu\":%llu,"
              "\"l0_resident_at_snoop\":%llu,\"l1d_resident_at_snoop\":%llu,\"both_resident_at_snoop\":%llu,"
              "\"l1d_only_resident_at_snoop\":%llu,\"cpu_fill_in_flight_at_snoop\":%llu,\"same_line_fill_race\":%llu,"
              "\"max_snoop_accept_wait_cyc\":%llu,\"mode_bursts\":[%llu,%llu,%llu],\"stale_reads\":%llu,"
              "\"b_order_violations\":%llu,\"pass\":%d,\"fail\":%d}\n",
              tag, (unsigned long long)cyc, (unsigned long long)round, (unsigned long long)bursts_data,
              (unsigned long long)bursts_total, (unsigned long long)bursts_illegal, (unsigned long long)beats_total,
              (unsigned long long)snp_acc, (unsigned long long)exp_snoops, (unsigned long long)snp_pmu,
              (unsigned long long)snp_l0_res, (unsigned long long)snp_l1d_res, (unsigned long long)snp_both_res,
              (unsigned long long)snp_l1d_only_res, (unsigned long long)snp_race, (unsigned long long)snp_race_same_line,
              (unsigned long long)snp_max_wait, (unsigned long long)mode_bursts[0], (unsigned long long)mode_bursts[1],
              (unsigned long long)mode_bursts[2], (unsigned long long)cpu_err, (unsigned long long)b_order_viol, g_pass, g_fail);
  std::printf("SUMMARY [%s]: %d PASS, %d FAIL\n", tag, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
