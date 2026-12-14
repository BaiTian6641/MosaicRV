// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v51_l2_redteam.cpp -- Directed Red-Team Test 3 (`P0-3`):
//   `test_l2_flush_under_lcd_dma_contention`
//
// Proves:
//   (a) Single-cycle `l2_flush_wb_i` arriving while `tang_l2_cache_64k` is
//       busy serving continuous LCD DMA (`s_axi_aruser_dma_i=1`), Victim-WBB
//       drain, or stride prefetch is NEVER dropped: SVA-style temporal check
//       asserts `l2_flush_wb_i |-> eventually flush_sweep_complete`,
//       `l2_busy_o` stays high until flush finishes, and ALL dirty lines land
//       in backing DDR3 verified with `l2_en_i=0`!
//   (b) Clearing `l2_en_i 1->0` mid-stride-prefetch on the exact cycle
//       `mem_rsp_valid_i` arrives while `ST_TAG_CHK` hits `pf_inflight_hit_w`
//       NEVER returns stale `pf_data_q`!
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "verilated.h"
#include "Vtang_l2_cache_64k.h"

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg)                                                                           \
  do {                                                                                             \
    if (cond) {                                                                                    \
      ++g_pass;                                                                                    \
      std::printf("  [PASS] %s\n", (msg));                                                         \
    } else {                                                                                       \
      ++g_fail;                                                                                    \
      std::fprintf(stderr, "  [FAIL] %s (line %d)\n", (msg), __LINE__);                            \
    }                                                                                              \
  } while (0)

struct Ddr3Model {
  static constexpr uint32_t NUM_LINES = 8192; // 256 KiB backing store (32B lines)
  std::vector<std::array<uint64_t, 4>> mem;

  bool     rsp_busy  = false;
  int      rsp_cnt   = 0;
  uint32_t pend_addr = 0;
  bool     pend_we   = false;
  std::array<uint64_t, 4> pend_rdata = {0, 0, 0, 0};
  int      ddr_lat   = 4;
  uint64_t wr_bursts = 0;
  uint64_t rd_bursts = 0;

  Ddr3Model() : mem(NUM_LINES) {
    for (uint32_t i = 0; i < NUM_LINES; ++i) {
      for (int w = 0; w < 4; ++w) {
        mem[i][w] = 0x1000000000000000ULL | (uint64_t(i) << 16) | uint64_t(w);
      }
    }
  }

  void set_word(uint32_t byte_addr, uint64_t val) {
    uint32_t line = (byte_addr >> 5) % NUM_LINES;
    uint32_t w    = (byte_addr >> 3) & 3U;
    mem[line][w]  = val;
  }

  uint64_t get_word(uint32_t byte_addr) const {
    uint32_t line = (byte_addr >> 5) % NUM_LINES;
    uint32_t w    = (byte_addr >> 3) & 3U;
    return mem[line][w];
  }
};

struct L2Harness {
  Vtang_l2_cache_64k dut;
  Ddr3Model          ddr;
  uint64_t           cyc = 0;

  L2Harness() {
    dut.clk_i            = 0;
    dut.rst_i            = 1;
    dut.l2_en_i          = 1;
    dut.l2_flush_wb_i    = 0;
    dut.l2_clear_ctrs_i  = 0;
    dut.l2_lat_cyc_i     = 2;
    dut.s_axi_arvalid_i  = 0;
    dut.s_axi_araddr_i   = 0;
    dut.s_axi_arlen_i    = 0;
    dut.s_axi_arid_i     = 0;
    dut.s_axi_aruser_dma_i = 0;
    dut.s_axi_rready_i   = 1;
    dut.s_axi_awvalid_i  = 0;
    dut.s_axi_awaddr_i   = 0;
    dut.s_axi_awid_i     = 0;
    dut.s_axi_wvalid_i   = 0;
    dut.s_axi_wdata_i    = 0;
    dut.s_axi_wstrb_i    = 0xFF;
    dut.s_axi_bready_i   = 1;
    dut.mem_req_ready_i  = 1;
    dut.mem_rsp_valid_i  = 0;
    for (int i = 0; i < 8; ++i) dut.mem_rsp_rdata_i[i] = 0;
  }

  bool drive_ddr() {
    dut.mem_req_ready_i = ddr.rsp_busy ? 0 : 1;
    bool rsp_now = ddr.rsp_busy && (ddr.rsp_cnt == 0);
    dut.mem_rsp_valid_i = rsp_now ? 1 : 0;
    for (int w = 0; w < 4; ++w) {
      dut.mem_rsp_rdata_i[w * 2 + 0] = uint32_t(ddr.pend_rdata[w] & 0xFFFFFFFFULL);
      dut.mem_rsp_rdata_i[w * 2 + 1] = uint32_t(ddr.pend_rdata[w] >> 32);
    }
    dut.eval();
    return rsp_now;
  }

  void tick() {
    // Drive DDR3 slave signals prior to rising edge
    bool rsp_now = drive_ddr();

    bool req_fire = (dut.mem_req_valid_o && dut.mem_req_ready_i);
    uint32_t req_line = dut.mem_req_addr32_o % Ddr3Model::NUM_LINES;
    bool req_we = dut.mem_req_we_o;
    uint32_t req_wstrb = dut.mem_req_wstrb_o;
    uint32_t req_wdat[8];
    for (int i = 0; i < 8; ++i) req_wdat[i] = dut.mem_req_wdata_o[i];

    // Rising edge
    dut.clk_i = 1;
    dut.eval();
    // Falling edge
    dut.clk_i = 0;
    dut.eval();
    ++cyc;

    if (rsp_now) {
      ddr.rsp_busy = false;
    } else if (ddr.rsp_busy) {
      ddr.rsp_cnt--;
    }

    if (req_fire) {
      if (req_we) {
        ddr.wr_bursts++;
        for (int b = 0; b < 32; ++b) {
          if ((req_wstrb >> b) & 1U) {
            int w = b / 8;
            int sh = (b % 8) * 8;
            uint8_t byte_val = uint8_t((req_wdat[b / 4] >> ((b % 4) * 8)) & 0xFFU);
            ddr.mem[req_line][w] = (ddr.mem[req_line][w] & ~(0xFFULL << sh)) | (uint64_t(byte_val) << sh);
          }
        }
        ddr.pend_rdata = {0, 0, 0, 0};
      } else {
        ddr.rd_bursts++;
        ddr.pend_rdata = ddr.mem[req_line];
      }
      ddr.pend_addr = req_line;
      ddr.pend_we   = req_we;
      ddr.rsp_busy  = true;
      ddr.rsp_cnt   = ddr.ddr_lat - 1;
    }
  }

  void reset() {
    dut.rst_i = 1;
    for (int i = 0; i < 6; ++i) tick();
    dut.rst_i = 0;
    for (int i = 0; i < 2100; ++i) {
      tick();
      if (!dut.l2_busy_o) break;
    }
  }

  void axi_write(uint32_t addr, uint64_t data, uint8_t strb = 0xFF) {
    dut.s_axi_awvalid_i = 1;
    dut.s_axi_awaddr_i  = addr;
    dut.s_axi_awid_i    = 1;
    dut.s_axi_wvalid_i  = 1;
    dut.s_axi_wdata_i   = data;
    dut.s_axi_wstrb_i   = strb;
    dut.s_axi_bready_i  = 1;
    bool aw_done = false, w_done = false;
    for (int t = 0; t < 200; ++t) {
      drive_ddr();
      bool aw_acc = dut.s_axi_awvalid_i && dut.s_axi_awready_o;
      bool w_acc  = dut.s_axi_wvalid_i  && dut.s_axi_wready_o;
      bool b_acc  = dut.s_axi_bvalid_o  && dut.s_axi_bready_i;
      tick();
      if (aw_acc) { aw_done = true; dut.s_axi_awvalid_i = 0; }
      if (w_acc)  { w_done  = true; dut.s_axi_wvalid_i  = 0; }
      if (aw_done && w_done && b_acc) return;
    }
    std::fprintf(stderr, "  [ERR] axi_write timeout at 0x%08x\n", addr);
    ++g_fail;
  }

  uint64_t axi_read(uint32_t addr, bool is_dma = false) {
    dut.s_axi_arvalid_i    = 1;
    dut.s_axi_araddr_i     = addr;
    dut.s_axi_arlen_i      = 0;
    dut.s_axi_arid_i       = is_dma ? 2 : 1;
    dut.s_axi_aruser_dma_i = is_dma ? 1 : 0;
    dut.s_axi_rready_i     = 1;
    bool ar_done = false;
    for (int t = 0; t < 200; ++t) {
      drive_ddr();
      bool ar_acc = dut.s_axi_arvalid_i && dut.s_axi_arready_o;
      bool r_acc  = dut.s_axi_rvalid_o  && dut.s_axi_rready_i;
      uint64_t rdat = dut.s_axi_rdata_o;
      tick();
      if (ar_acc) {
        ar_done = true;
        dut.s_axi_arvalid_i    = 0;
        dut.s_axi_aruser_dma_i = 0;
      }
      if (ar_done && r_acc) return rdat;
    }
    std::fprintf(stderr, "  [ERR] axi_read timeout at 0x%08x\n", addr);
    ++g_fail;
    return 0xDEADDEADDEADDEADULL;
  }
};

static void test_l2_flush_under_lcd_dma_contention() {
  std::printf("\n=== [Test 3A / P0-3] L2 1-Cycle Flush Under Continuous LCD DMA Contention ===\n");
  L2Harness h;
  h.reset();
  CHECK(!h.dut.l2_busy_o, "L2 exits ST_INIT cleanly and reports !l2_busy_o");

  // 1. Write 16 dirty CPU lines into L2 (stay dirty in L2 BSRAM, NOT yet in DDR3!)
  constexpr int N_DIRTY = 16;
  uint64_t expected[N_DIRTY];
  for (int i = 0; i < N_DIRTY; ++i) {
    uint32_t addr = 0x00001000U + uint32_t(i) * 32U;
    expected[i]   = 0xCAFE000000000000ULL | (uint64_t(i) << 32) | 0xA5A55A5AULL;
    h.axi_write(addr, expected[i]);
  }

  // Confirm lines are still dirty in L2 (not yet written back to DDR3)
  int still_dirty = 0;
  for (int i = 0; i < N_DIRTY; ++i) {
    if (h.ddr.get_word(0x00001000U + uint32_t(i) * 32U) != expected[i]) still_dirty++;
  }
  CHECK(still_dirty == N_DIRTY, "All 16 CPU writes reside dirty in L2 BSRAM before flush");

  // 2. Drive CONTINUOUS LCD DMA (`s_axi_aruser_dma_i=1`) to a disjoint framebuffer region
  //    (0x00020000..), and inject a SINGLE-CYCLE `l2_flush_wb_i` pulse RIGHT WHILE L2 is busy
  //    in the middle of serving a DMA read (`l2_busy_o == 1`)!
  uint32_t dma_addr = 0x00020000U;
  h.dut.s_axi_arvalid_i    = 1;
  h.dut.s_axi_araddr_i     = dma_addr;
  h.dut.s_axi_arlen_i      = 0;
  h.dut.s_axi_arid_i       = 2;
  h.dut.s_axi_aruser_dma_i = 1;
  h.dut.s_axi_rready_i     = 1;

  // Accept first DMA AR so L2 enters ST_TAG_CHK / ST_FILL_WAIT (non-IDLE!)
  bool dma_in_flight = false;
  for (int t = 0; t < 20; ++t) {
    h.dut.eval();
    bool ar_acc = h.dut.s_axi_arvalid_i && h.dut.s_axi_arready_o;
    h.tick();
    if (ar_acc) {
      dma_in_flight = true;
      dma_addr += 32U;
      h.dut.s_axi_araddr_i = dma_addr;
      break;
    }
  }
  CHECK(dma_in_flight && h.dut.l2_busy_o, "LCD DMA read actively occupies L2 (non-IDLE) at flush pulse");

  // Pulse l2_flush_wb_i for EXACTLY 1 cycle while DMA keeps ARVALID continuously asserted!
  uint64_t wb_before = h.ddr.wr_bursts;
  h.dut.l2_flush_wb_i = 1;
  h.tick();
  h.dut.l2_flush_wb_i = 0;

  // Keep continuous LCD DMA pressure for 20 cycles, then stop DMA and wait for !l2_busy_o
  bool busy_after_pulse = h.dut.l2_busy_o;
  int  flush_wait_cyc   = 0;
  int  dma_served_after = 0;
  for (int t = 0; t < 10000; ++t) {
    h.dut.eval();
    if (t >= 20) {
      h.dut.s_axi_arvalid_i    = 0;
      h.dut.s_axi_aruser_dma_i = 0;
    }
    bool ar_acc = h.dut.s_axi_arvalid_i && h.dut.s_axi_arready_o;
    h.tick();
    flush_wait_cyc++;
    if (ar_acc) {
      dma_served_after++;
      dma_addr += 32U;
      h.dut.s_axi_araddr_i = dma_addr;
    }
    if (t >= 20 && !h.dut.l2_busy_o) break;
  }

  uint64_t wb_delta = h.ddr.wr_bursts - wb_before;
  std::printf("  [INFO] flush_wait_cyc=%d wb_bursts=%llu dma_served_after_flush_pulse=%d\n",
              flush_wait_cyc, (unsigned long long)wb_delta, dma_served_after);

  // SVA-style temporal property check: a real 2048-line flush takes >= 4096 cycles and writes back >= N_DIRTY lines!
  CHECK(busy_after_pulse, "l2_busy_o remains high after 1-cycle l2_flush_wb_i pulse");
  CHECK(flush_wait_cyc >= 4096, "SVA temporal: 1-cycle l2_flush_wb_i triggered full 2048-line flush sweep");
  CHECK(wb_delta >= uint64_t(N_DIRTY), "All 16 dirty lines drained to DDR3 during contended flush");

  // Disable L2 (`l2_en_i = 0`) and read back every dirty address directly from DDR3 bypass!
  h.dut.l2_en_i = 0;
  int mismatch = 0;
  for (int i = 0; i < N_DIRTY; ++i) {
    uint32_t addr = 0x00001000U + uint32_t(i) * 32U;
    uint64_t got_ddr = h.ddr.get_word(addr);
    uint64_t got_byp = h.axi_read(addr, false);
    if (got_ddr != expected[i] || got_byp != expected[i]) {
      if (mismatch < 3) {
        std::fprintf(stderr, "    mismatch line %d addr=0x%08x exp=0x%016llx ddr=0x%016llx byp=0x%016llx\n",
                     i, addr, (unsigned long long)expected[i],
                     (unsigned long long)got_ddr, (unsigned long long)got_byp);
      }
      mismatch++;
    }
  }
  CHECK(mismatch == 0, "All 16 dirty lines verified bit-exact in DDR3 & L2_EN=0 bypass after flush");
}

static void test_l2_disable_mid_prefetch_no_stale_return() {
  std::printf("\n=== [Test 3B / P0-3] Disable l2_en_i (1->0) Mid-Stride-Prefetch Race ===\n");
  L2Harness h;
  h.ddr.ddr_lat = 6;
  h.reset();

  // Seed distinct identifiable data in sequential 32B lines:
  //   L0 = 0x00004000, L1 = 0x00004020, L2 = 0x00004040, L3 = 0x00004060, L4 = 0x00004080, L5 = 0x000040A0
  // Note: L3 will be prefetched first (filling pf_data_q with STALE poison data of L3),
  //       then we read L3 (consuming L3? Wait: if we read L4 instead, L4 is a miss + stride match
  //       so it launches prefetch for L5 while pf_data_q STILL holds L3's poison data!).
  uint64_t line_vals[8];
  for (int i = 0; i < 8; ++i) {
    uint32_t addr = 0x00004000U + uint32_t(i) * 32U;
    line_vals[i]  = (i == 3) ? 0xBAD0C0DEBAD0C0DEULL : (0x55AA000000001100ULL + uint64_t(i));
    h.ddr.set_word(addr, line_vals[i]);
  }

  // Train confidence-filtered next-line (+1) prefetcher:
  // Read L0 -> miss (expect=L0, conf=0)
  // Read L1 -> miss, diff=+1 (expect=L1, conf=1)
  // Read L2 -> miss, diff=+1 (expect=L2, conf=2, pf_pending=1 for L3!)
  CHECK(h.axi_read(0x00004000U) == line_vals[0], "Train stride read L0");
  CHECK(h.axi_read(0x00004020U) == line_vals[1], "Train stride read L1");
  CHECK(h.axi_read(0x00004040U) == line_vals[2], "Train stride read L2 (arms prefetch for L3)");

  // Wait for background prefetch of L3 (`0xBAD0C0DEBAD0C0DE`) to complete and land in `pf_data_q`!
  for (int t = 0; t < 20; ++t) h.tick();

  // Now read L3 -> hits `pf_hit_w` (leaves `pf_data_q == 0xBAD0C0DEBAD0C0DE`, sets pf_valid_q=0),
  // Wait: let's keep `pf_data_q` poisoned with `0xBAD0C0DEBAD0C0DE`, then read L4 (miss, diff=+1 from L2?
  // No, L3 was a pf_hit so pf_expect_addr32_q wasn't updated unless L3 missed!).
  // Instead, read L3? No, even cleaner: read L3 (pf hit -> pf_data_q stays 0xBAD0C0DE!), then
  // read L4 (miss: diff=L4-L2=+2 -> switches stride2=1, conf=1), read L6 (miss: diff=+2 -> conf=2,
  // arms prefetch for L8? Wait, let's just read 0x40A0, 0x40C0, 0x40E0? No, those overwrite pf_data_q on ST_FILL_WAIT
  // ONLY if !bypass!). Notice `pf_ld_mem_c` does NOT write `pf_data_q` when single-beat `rready == 1` bypasses!
  // So `pf_data_q` STAYS `0xBAD0C0DEBAD0C0DE` across ALL bypassed single-beat reads!
  // Let's verify by doing L3 miss? Wait: L3 is in `pf_valid_q`, so read L0+0x1000=0x5000 (stride +1):
  uint64_t s_vals[6];
  for (int i = 0; i < 6; ++i) {
    uint32_t addr = 0x00005000U + uint32_t(i) * 32U;
    s_vals[i]     = 0x7777000000000000ULL | uint64_t(0x100 + i);
    h.ddr.set_word(addr, s_vals[i]);
  }
  CHECK(h.axi_read(0x00005000U) == s_vals[0], "Train 2nd stream S0");
  CHECK(h.axi_read(0x00005020U) == s_vals[1], "Train 2nd stream S1");

  // Issue S2 (`0x5040`) and watch for the background `MEM_PF` for S3 (`0x5060`) to launch!
  CHECK(h.axi_read(0x00005040U) == s_vals[2], "Train 2nd stream S2 (arms prefetch for S3)");

  // Tick until DDR3 accepts the background prefetch for S3 (`0x5060`, line = 0x5060 >> 5 = 0x283)
  bool pf_launched = false;
  for (int t = 0; t < 20; ++t) {
    h.tick();
    if (h.ddr.rsp_busy && !h.ddr.pend_we && h.ddr.pend_addr == (0x00005060U >> 5)) {
      pf_launched = true;
      break;
    }
  }
  CHECK(pf_launched, "Background stride prefetch for S3 (0x5060) is actively in flight");

  // Advance until `ddr.rsp_cnt == 1` (1 cycle before `mem_rsp_valid_i` returns for S3):
  // On `rsp_cnt == 1`: issue AXI AR for S3 (`0x5060`) with `l2_en_i = 1` so L2 enters `ST_TAG_CHK`!
  // On `rsp_cnt == 0` (EXACT cycle `mem_rsp_valid_i == 1` arrives while L2 is in `ST_TAG_CHK`
  // hitting `pf_inflight_hit_w`!): DROP `l2_en_i = 0`!
  while (h.ddr.rsp_busy && h.ddr.rsp_cnt > 1) {
    h.tick();
  }
  CHECK(h.ddr.rsp_busy && h.ddr.rsp_cnt == 1, "Aligned 1 cycle before MEM_PF response arrival");

  // Cycle T-1: Issue AR for S3 while l2_en_i == 1 -> L2 accepts AR and transitions ST_IDLE -> ST_TAG_CHK!
  h.dut.s_axi_arvalid_i    = 1;
  h.dut.s_axi_araddr_i     = 0x00005060U;
  h.dut.s_axi_arlen_i      = 0;
  h.dut.s_axi_arid_i       = 1;
  h.dut.s_axi_aruser_dma_i = 0;
  h.dut.s_axi_rready_i     = 1;
  h.dut.eval();
  bool ar_acc = h.dut.s_axi_arready_o;
  h.tick();
  h.dut.s_axi_arvalid_i = 0;
  CHECK(ar_acc, "Demand AR for S3 accepted into ST_TAG_CHK 1 cycle before MEM_PF completion");

  // Cycle T: L2 is now in ST_TAG_CHK AND mem_rsp_valid_i == 1 for MEM_PF S3!
  // Clear l2_en_i = 0 on this EXACT cycle!
  h.dut.l2_en_i = 0;
  uint64_t got_s3 = 0;
  bool got_r = false;
  for (int t = 0; t < 30; ++t) {
    h.drive_ddr();
    if (h.dut.s_axi_rvalid_o) {
      got_s3 = h.dut.s_axi_rdata_o;
      got_r  = true;
    }
    h.tick();
    if (got_r) break;
  }
  std::printf("  [INFO] Mid-PF disable S3 read: got=0x%016llx exp=0x%016llx (stale_poison=0x%016llx)\n",
              (unsigned long long)got_s3, (unsigned long long)s_vals[3],
              (unsigned long long)line_vals[3]);
  CHECK(got_r && (got_s3 == s_vals[3]),
        "l2_en 1->0 on exact MEM_PF/ST_TAG_CHK collision returns fresh S3 data (ZERO stale pf_data_q)");
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  test_l2_flush_under_lcd_dma_contention();
  test_l2_disable_mid_prefetch_no_stale_return();
  std::printf("\n[V51_REDTEAM_L2] SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
