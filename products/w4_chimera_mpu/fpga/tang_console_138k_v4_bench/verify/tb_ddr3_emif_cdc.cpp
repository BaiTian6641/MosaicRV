// SPDX-License-Identifier: Apache-2.0
// Dedicated Dual-Asynchronous-Clock Verilator Testbench for `tang_ddr3_subsys.sv`
// compiled WITH `-DGOWIN_DDR3_EMIF` (Audit Fix #7!).
// Drives `clk_i` (29.762 MHz) and `ddr_mem_clk_i` (78.125 MHz — non-integer prime ratio!)
// independently to verify:
//   1. Calibration handshake (`ddr_calib_done_o`) across async CDC
//   2. 512 randomized back-to-back 256-bit writes, partial byte-masked writes, and reads
//   3. Exact active-HIGH `mem_req_wstrb_i` -> active-LOW Gowin `wr_data_mask` inversion
//   4. Mid-run SoC soft-reset (`rst_i`) toggle phase-lock preservation!
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "verilated.h"
#include "Vtang_ddr3_subsys.h"

static int g_pass = 0, g_fail = 0;
#define CHECK(c, m) do { if (c) { ++g_pass; std::printf("  [PASS] %s\n", (m)); } \
                         else   { ++g_fail; std::fprintf(stderr, "  [FAIL] %s\n", (m)); } } while (0)

struct CdcHarness {
  Vtang_ddr3_subsys dut;
  // Independent picosecond timers: clk_i = 33600 ps (29.762 MHz), ddr_ui_clk = 12800 ps (78.125 MHz)
  uint64_t t_ps = 0;
  uint64_t next_soc_ps = 16800;
  uint64_t next_ddr_ps = 6400;

  CdcHarness() {
    dut.clk_i = 0;
    dut.rst_i = 1;
    dut.ddr_ref_clk_i = 0;
    dut.ddr_mem_clk_i = 0;
    dut.ddr_pll_lock_i = 0;
    dut.mem_req_valid_i = 0;
    dut.mem_req_we_i = 0;
    dut.mem_req_addr32_i = 0;
    for (int i = 0; i < 8; ++i) dut.mem_req_wdata_i[i] = 0;
    dut.mem_req_wstrb_i = 0;
    dut.ddr_lat_cyc_i = 0;
    dut.is_dma_i = 0;
    dut.eval();
  }

  void step_soc_cycle() {
    bool rose = false, fell = false;
    while (!(rose && fell)) {
      if (next_ddr_ps <= next_soc_ps) {
        t_ps = next_ddr_ps;
        next_ddr_ps += 6400;
        dut.ddr_mem_clk_i ^= 1;
        dut.ddr_ref_clk_i = dut.ddr_mem_clk_i;
        dut.eval();
      } else {
        t_ps = next_soc_ps;
        next_soc_ps += 16800;
        dut.clk_i ^= 1;
        dut.eval();
        if (dut.clk_i) rose = true;
        else if (rose) fell = true;
      }
    }
  }

  bool do_write(uint32_t addr32, const std::array<uint32_t, 8>& data, uint32_t wstrb) {
    dut.mem_req_valid_i = 1;
    dut.mem_req_we_i = 1;
    dut.mem_req_addr32_i = addr32;
    for (int i = 0; i < 8; ++i) dut.mem_req_wdata_i[i] = data[i];
    dut.mem_req_wstrb_i = wstrb;
    int guard = 0;
    while (!dut.mem_req_ready_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    step_soc_cycle();
    dut.mem_req_valid_i = 0;
    guard = 0;
    while (!dut.mem_rsp_valid_o && guard++ < 500) step_soc_cycle();
    return (guard < 500);
  }

  bool do_read(uint32_t addr32, std::array<uint32_t, 8>& out) {
    dut.mem_req_valid_i = 1;
    dut.mem_req_we_i = 0;
    dut.mem_req_addr32_i = addr32;
    dut.mem_req_wstrb_i = 0;
    int guard = 0;
    while (!dut.mem_req_ready_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    step_soc_cycle();
    dut.mem_req_valid_i = 0;
    guard = 0;
    while (!dut.mem_rsp_valid_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    for (int i = 0; i < 8; ++i) out[i] = dut.mem_rsp_rdata_o[i];
    return true;
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  CdcHarness h;

  std::printf("=== Dedicated Real-EMIF Dual-Async-Clock CDC Verilator Test ===\n");
  CHECK(h.dut.ddr_is_real_emif_o == 1, "Compiled with -DGOWIN_DDR3_EMIF (ddr_is_real_emif_o == 1)");

  for (int i = 0; i < 8; ++i) h.step_soc_cycle();
  h.dut.ddr_pll_lock_i = 1;
  h.dut.rst_i = 0;

  int cal_wait = 0;
  while (!h.dut.ddr_calib_done_o && cal_wait++ < 500) h.step_soc_cycle();
  CHECK(h.dut.ddr_calib_done_o == 1 && cal_wait < 500, "Async DDR3 init_calib_complete synced cleanly to SoC clock");

  // Golden software model of 1024 x 32-byte blocks
  std::vector<std::array<uint8_t, 32>> ref(1024);
  for (auto& b : ref) b.fill(0);

  uint32_t rng = 0x1337C0DEU;
  auto next_u32 = [&]() -> uint32_t {
    rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
    return rng;
  };

  // Phase 1: 256 full-line writes + immediate readback + masked partial overwrites
  int wr_err = 0, rd_err = 0, mask_err = 0;
  for (uint32_t i = 0; i < 256; ++i) {
    uint32_t idx = (i * 3 + 7) & 1023U;
    std::array<uint32_t, 8> w{};
    for (int k = 0; k < 8; ++k) {
      w[k] = next_u32();
      std::memcpy(&ref[idx][k * 4], &w[k], 4);
    }
    if (!h.do_write(idx, w, 0xFFFFFFFFU)) { wr_err++; break; }
  }
  for (uint32_t i = 0; i < 256; ++i) {
    uint32_t idx = (i * 3 + 7) & 1023U;
    std::array<uint32_t, 8> r{};
    if (!h.do_read(idx, r)) { rd_err++; break; }
    for (int k = 0; k < 8; ++k) {
      uint32_t exp = 0;
      std::memcpy(&exp, &ref[idx][k * 4], 4);
      if (r[k] != exp) rd_err++;
    }
  }
  CHECK(wr_err == 0 && rd_err == 0, "256 full 256-bit async CDC write-all / read-all transactions bit-exact");

  // Phase 2: 256 partial byte-masked writes (random 32-bit wstrb!) + readback verification
  for (uint32_t i = 0; i < 256; ++i) {
    uint32_t idx = (i * 3 + 7) & 1023U;
    uint32_t wstrb = next_u32();
    std::array<uint32_t, 8> w{};
    for (int k = 0; k < 8; ++k) w[k] = next_u32();
    uint8_t wb[32];
    std::memcpy(wb, w.data(), 32);
    for (int b = 0; b < 32; ++b) {
      if ((wstrb >> b) & 1U) ref[idx][b] = wb[b];
    }
    if (!h.do_write(idx, w, wstrb)) { mask_err++; break; }
    std::array<uint32_t, 8> r{};
    if (!h.do_read(idx, r)) { mask_err++; break; }
    if (std::memcmp(r.data(), ref[idx].data(), 32) != 0) mask_err++;
  }
  CHECK(mask_err == 0, "256 random byte-masked 256-bit async CDC writes & readbacks bit-exact");

  // Phase 3: SoC soft-reset (`rst_i=1`) while DDR3 stays live -> toggle phase-lock must survive!
  h.dut.rst_i = 1;
  for (int i = 0; i < 12; ++i) h.step_soc_cycle();
  h.dut.rst_i = 0;
  for (int i = 0; i < 4; ++i) h.step_soc_cycle();

  int post_rst_err = 0;
  for (uint32_t i = 0; i < 32; ++i) {
    uint32_t idx = (i * 3 + 7) & 1023U;
    std::array<uint32_t, 8> r{};
    if (!h.do_read(idx, r) || std::memcmp(r.data(), ref[idx].data(), 32) != 0) post_rst_err++;
  }
  CHECK(post_rst_err == 0, "Post-soft-reset CDC toggle phase-lock preserved (32/32 reads bit-exact)");

  std::printf("SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
