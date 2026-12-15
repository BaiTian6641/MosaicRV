// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v55_sram_xip_psram.cpp -- Standalone Verilator -Wall Verification Suite
// for W1.5 (Lake Wingra) v5.5 Track B:
//   Mode 1 (-DTEST_MAIN_SRAM [-DTEST_ASIC_MBIST] -DMAIN_SRAM_KB_VAL=<64|256|1024>):
//     * `tang_main_sram_axi` parameterized at 64 KiB, 256 KiB, and 1024 KiB
//       (+ ICS55 55nm 16-macro hard-SRAM override + MBIST collar under POISON_INIT)
//     * 1-cycle single-beat & 4-beat burst R/W, byte-accurate wstrb, 256-bit
//       `s0_fill256_valid_o` / `s0_fill256_data_o` exactness, strict OOB DECERR
//       (zero wraparound), PMU counter verification.
//   Mode 2 (-DTEST_XIP_PSRAM):
//     * `tang_xip_cache_prefetch` + dual-CS `tang_spi_flash` + behavioral 16 MiB
//       SPI Mode-0 `CS0#` Flash & `CS1#` PSRAM models
//     * XIP fetch (ARLEN=3) + .rodata (ARLEN=0) + 256-bit fill256 + prefetch PMUs
//       + Flash write SLVERR + coherent PSRAM R/W + dirty 32B eviction writeback
//       + explicit `flush_i` coherency (single & dual dirty ways) + SPI MMIO abort.
//   Mode 3 (-DTEST_HUB_SUBSYS):
//     * `tang_axi4_smart_hub` (`PIPE_SLAVE=0` & `PIPE_SLAVE=1`) routing M0/M1 to
//       `SLV0` (`tang_main_sram_axi`) and `SLV1` (`tang_xip_cache_prefetch` +
//       dual-CS `tang_spi_flash`), verifying end-to-end SRAM/Flash/PSRAM routing,
//       `m1_fill256_*` from BOTH SLV0 and SLV1, `m1_arlen_i=3` bursts, and errors.
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "verilated.h"

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg)                                                   \
  do {                                                                     \
    if (cond) {                                                            \
      ++g_pass;                                                            \
      std::printf("  [PASS] %s\n", (msg));                                 \
    } else {                                                               \
      ++g_fail;                                                            \
      std::fprintf(stderr, "  [FAIL] %s\n", (msg));                        \
    }                                                                      \
  } while (0)

// Behavioral SPI Mode-0 Device Model (16 MiB, supports 0x03 Read & optional 0x02 Write)
struct SpiMemModel {
  std::vector<uint8_t> mem;
  bool writable;
  bool prev_sck = false;
  bool prev_cs_n = true;
  int bit_cnt = 0;
  int byte_idx = 0;
  uint8_t rx_byte = 0;
  uint8_t cmd = 0;
  uint32_t addr = 0;
  uint8_t tx_byte = 0xFF;
  uint64_t read_bytes = 0;
  uint64_t write_bytes = 0;
  bool miso_out = true;

  SpiMemModel(size_t sz, bool wr) : mem(sz, 0xFF), writable(wr) {}

  uint64_t read64(uint32_t a) const {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
      v |= uint64_t(mem[(a + i) % mem.size()]) << (i * 8);
    }
    return v;
  }

  void write64(uint32_t a, uint64_t v) {
    for (int i = 0; i < 8; ++i) {
      mem[(a + i) % mem.size()] = uint8_t((v >> (i * 8)) & 0xFFu);
    }
  }

  bool step(bool cs_n, bool sck, bool mosi) {
    if (cs_n) {
      prev_cs_n = true;
      prev_sck  = sck;
      bit_cnt   = 0;
      byte_idx  = 0;
      cmd       = 0;
      addr      = 0;
      tx_byte   = 0xFF;
      miso_out  = true;
      return true;
    }
    if (prev_cs_n && !cs_n) {
      // CS# falling edge
      bit_cnt  = 0;
      byte_idx = 0;
      cmd      = 0;
      addr     = 0;
      rx_byte  = 0;
      tx_byte  = 0xFF;
      miso_out = true;
    }
    bool rise = (!prev_sck && sck);
    bool fall = (prev_sck && !sck);

    if (rise) {
      rx_byte = uint8_t((rx_byte << 1) | (mosi ? 1u : 0u));
      bit_cnt++;
      if (bit_cnt == 8) {
        bit_cnt = 0;
        if (byte_idx == 0) {
          cmd = rx_byte;
        } else if (byte_idx == 1) {
          addr = uint32_t(rx_byte) << 16;
        } else if (byte_idx == 2) {
          addr |= uint32_t(rx_byte) << 8;
        } else if (byte_idx == 3) {
          addr |= uint32_t(rx_byte);
          if (cmd == 0x03) {
            tx_byte = mem[addr % mem.size()];
          }
        } else {
          if (cmd == 0x03) {
            addr = (addr + 1u) & 0x00FFFFFFu;
            read_bytes++;
            tx_byte = mem[addr % mem.size()];
          } else if (cmd == 0x02 && writable) {
            mem[addr % mem.size()] = rx_byte;
            addr = (addr + 1u) & 0x00FFFFFFu;
            write_bytes++;
          }
        }
        byte_idx++;
      }
    }
    if (fall) {
      if (cmd == 0x03 && byte_idx >= 4) {
        miso_out = ((tx_byte >> (7 - bit_cnt)) & 1u) != 0;
      } else {
        miso_out = true;
      }
    }

    prev_cs_n = cs_n;
    prev_sck  = sck;
    return miso_out;
  }
};

static bool check_fill256_words(const uint32_t* w32, const std::array<uint64_t, 4>& exp) {
  for (int i = 0; i < 4; ++i) {
    uint64_t got = (uint64_t(w32[i * 2 + 1]) << 32) | uint64_t(w32[i * 2]);
    if (got != exp[i]) return false;
  }
  return true;
}

// ============================================================================
// MODE 1: Standalone `tang_main_sram_axi` (64 KiB, 256 KiB, 1024 KiB + ASIC MBIST)
// ============================================================================
#ifdef TEST_MAIN_SRAM
#include "Vtang_main_sram_axi.h"

#ifndef MAIN_SRAM_KB_VAL
#define MAIN_SRAM_KB_VAL 64
#endif

struct MainSramHarness {
  Vtang_main_sram_axi dut;

  MainSramHarness() {
    dut.clk_i             = 0;
    dut.rst_i             = 1;
    dut.clear_ctrs_i      = 0;
    dut.s_axi_arvalid_i   = 0;
    dut.s_axi_araddr_i    = 0;
    dut.s_axi_arlen_i     = 0;
    dut.s_axi_arid_i      = 0;
    dut.s_axi_aruser_dma_i = 0;
    dut.s_axi_rready_i    = 1;
    dut.s_axi_awvalid_i   = 0;
    dut.s_axi_awaddr_i    = 0;
    dut.s_axi_awid_i      = 0;
    dut.s_axi_wvalid_i    = 0;
    dut.s_axi_wdata_i     = 0;
    dut.s_axi_wstrb_i     = 0xFF;
    dut.s_axi_bready_i    = 1;
    dut.mbist_en_i        = 0;
    dut.mbist_we_i        = 0;
    dut.mbist_macro_sel_i = 0;
    dut.mbist_addr_i      = 0;
    dut.mbist_din_i       = 0;
    dut.eval();
  }

  void tick() {
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  }

  void reset() {
    dut.rst_i = 1;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst_i = 0;
    dut.eval();
  }

  uint8_t axi_write(uint32_t off, uint64_t data, uint8_t strb = 0xFF, uint8_t id = 1,
                    int aw_delay = 0, int w_delay = 0, int b_bp = 0, int* lat_out = nullptr) {
    bool aw_done = false, w_done = false;
    int cyc = 0;
    int accept_cyc = -1;
    int b_wait = 0;
    uint8_t resp = 0xFF;
    for (; cyc < 32; ++cyc) {
      dut.s_axi_awvalid_i = (!aw_done && cyc >= aw_delay) ? 1 : 0;
      dut.s_axi_awaddr_i  = off;
      dut.s_axi_awid_i    = id;
      dut.s_axi_wvalid_i  = (!w_done && cyc >= w_delay) ? 1 : 0;
      dut.s_axi_wdata_i   = data;
      dut.s_axi_wstrb_i   = strb;
      dut.s_axi_bready_i  = (b_wait >= b_bp) ? 1 : 0;
      dut.eval();

      bool aw_hs = dut.s_axi_awvalid_i && dut.s_axi_awready_o;
      bool w_hs  = dut.s_axi_wvalid_i  && dut.s_axi_wready_o;
      bool b_hs  = dut.s_axi_bvalid_o  && dut.s_axi_bready_i;
      if (dut.s_axi_bvalid_o && !dut.s_axi_bready_i) b_wait++;
      if (b_hs) {
        resp = dut.s_axi_bresp_o;
        if (lat_out && accept_cyc >= 0) *lat_out = cyc - accept_cyc;
      }
      tick();
      if (aw_hs) aw_done = true;
      if (w_hs)  w_done  = true;
      if (aw_done && w_done && accept_cyc < 0) accept_cyc = cyc;
      if (b_hs) break;
    }
    dut.s_axi_awvalid_i = 0;
    dut.s_axi_wvalid_i  = 0;
    dut.s_axi_bready_i  = 1;
    dut.eval();
    return resp;
  }

  struct ReadRes {
    std::vector<uint64_t> data;
    std::vector<uint8_t>  resp;
    std::vector<bool>     last;
    std::vector<bool>     fill256_v;
    std::array<uint64_t, 4> fill256_b0{};
    int beat0_lat = -1;
  };

  ReadRes axi_read(uint32_t off, uint8_t arlen = 0, uint8_t id = 1, int r_bp = 0) {
    ReadRes r;
    bool ar_done = false;
    int ar_cyc = -1;
    int bp = 0;
    for (int cyc = 0; cyc < 40; ++cyc) {
      dut.s_axi_arvalid_i = !ar_done ? 1 : 0;
      dut.s_axi_araddr_i  = off;
      dut.s_axi_arlen_i   = arlen;
      dut.s_axi_arid_i    = id;
      dut.s_axi_rready_i  = (bp >= r_bp) ? 1 : 0;
      dut.eval();

      bool ar_hs = dut.s_axi_arvalid_i && dut.s_axi_arready_o;
      bool r_hs  = dut.s_axi_rvalid_o  && dut.s_axi_rready_i;
      if (dut.s_axi_rvalid_o && !dut.s_axi_rready_i) bp++;
      if (r_hs) {
        if (r.data.empty() && ar_cyc >= 0) r.beat0_lat = cyc - ar_cyc;
        if (r.data.empty()) {
          for (int k = 0; k < 4; ++k) {
            r.fill256_b0[k] = (uint64_t(dut.s0_fill256_data_o[k * 2 + 1]) << 32) |
                              uint64_t(dut.s0_fill256_data_o[k * 2]);
          }
        }
        r.data.push_back(dut.s_axi_rdata_o);
        r.resp.push_back(dut.s_axi_rresp_o);
        r.last.push_back(dut.s_axi_rlast_o != 0);
        r.fill256_v.push_back(dut.s0_fill256_valid_o != 0);
      }
      bool done = r_hs && dut.s_axi_rlast_o;
      tick();
      if (ar_hs) { ar_done = true; ar_cyc = cyc; }
      if (done) break;
    }
    dut.s_axi_arvalid_i = 0;
    dut.s_axi_rready_i  = 1;
    dut.eval();
    return r;
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const uint32_t kb = MAIN_SRAM_KB_VAL;
  const uint32_t sram_bytes = kb * 1024u;
  std::printf("=== [Track B] tang_main_sram_axi Verification (MAIN_SRAM_KB=%u%s) ===\n",
              kb,
#ifdef TEST_ASIC_MBIST
              ", ICS55 ASIC + MBIST"
#else
              ", Generic BSRAM"
#endif
  );

  MainSramHarness h;
  h.reset();

  // 1. Write 4 banks of Line 0 (0x00..0x18), Mid Line, and Last Line (sram_bytes - 32..sram_bytes - 8)
  std::array<uint32_t, 3> test_lines = {0u, sram_bytes / 2u, sram_bytes - 32u};
  bool wr_ok = true;
  bool wr_1cyc_ok = true;
  for (size_t li = 0; li < test_lines.size(); ++li) {
    uint32_t base = test_lines[li];
    for (int b = 0; b < 4; ++b) {
      uint64_t pat = (0xA500000000000000ULL | (uint64_t(li + 1) << 40) | (uint64_t(b) << 32) | (base + b * 8));
      int lat = -1;
      uint8_t br = h.axi_write(base + b * 8, pat, 0xFF, 1, 0, 0, 0, &lat);
      if (br != 0) wr_ok = false;
      if (lat != 1) wr_1cyc_ok = false;
    }
  }
  CHECK(wr_ok && wr_1cyc_ok, "1.1: 1-cycle 64-bit AXI4 writes across low/mid/last lines (all 4 banks) OKAY");

  // 2. Single-beat & 4-beat burst reads + 1-cycle s0_fill256_valid_o / s0_fill256_data_o exact match!
  bool rd1_ok = true, rd4_ok = true, fill256_ok = true, rd_1cyc_ok = true;
  for (size_t li = 0; li < test_lines.size(); ++li) {
    uint32_t base = test_lines[li];
    std::array<uint64_t, 4> exp;
    for (int b = 0; b < 4; ++b) {
      exp[b] = (0xA500000000000000ULL | (uint64_t(li + 1) << 40) | (uint64_t(b) << 32) | (base + b * 8));
    }
    // Single-beat read of bank 2 (+0x10)
    auto r1 = h.axi_read(base + 16, 0, 1, 0);
    if (r1.data.size() != 1 || r1.data[0] != exp[2] || r1.resp[0] != 0 || !r1.last[0]) rd1_ok = false;
    if (r1.beat0_lat != 1) rd_1cyc_ok = false;
    if (!r1.fill256_v[0] || r1.fill256_b0 != exp) fill256_ok = false;

    // 4-beat burst read (ARLEN=3) with 2 cycles of RREADY=0 backpressure!
    auto r4 = h.axi_read(base, 3, 0, 2);
    if (r4.data.size() != 4) rd4_ok = false;
    else {
      for (int b = 0; b < 4; ++b) {
        if (r4.data[b] != exp[b] || r4.resp[b] != 0 || r4.last[b] != (b == 3) || !r4.fill256_v[b]) rd4_ok = false;
      }
      if (r4.fill256_b0 != exp) fill256_ok = false;
    }
  }
  CHECK(rd1_ok && rd_1cyc_ok, "1.2: 1-cycle single-beat reads (ARLEN=0) return exact data");
  CHECK(rd4_ok && fill256_ok, "1.3: 4-beat burst reads (ARLEN=3) + 1-cycle 256-bit s0_fill256 exact under backpressure");

  // 3. Byte-accurate wstrb + decoupled AW-before-W & W-before-AW ordering!
  uint8_t br_aw_first = h.axi_write(0x20, 0x1122334455667788ULL, 0xFF, 1, 0, 2, 1);
  uint8_t br_w_first  = h.axi_write(0x20, 0xAABBCCDDEEFF0099ULL, 0xA5, 1, 2, 0, 1);
  // Mask 0xA5 = 0b1010_0101 -> bytes 7,5,2,0 replaced; 6,4,3,1 preserved
  // Expected: 0xAA_22_CC_44_55_FF_77_99
  auto r_mask = h.axi_read(0x20, 0, 1, 0);
  CHECK(br_aw_first == 0 && br_w_first == 0 && r_mask.data.size() == 1 &&
            r_mask.data[0] == 0xAA22CC4455FF7799ULL,
        "1.4: Byte-accurate wstrb (0xA5) + decoupled AW/W orderings + BREADY backpressure exact");

  // 4. Strict OOB DECERR (zero silent wraparound!)
  uint64_t orig_addr0 = h.axi_read(0x0, 0, 1, 0).data[0];
  uint8_t br_oob0 = h.axi_write(sram_bytes,     0xDEADBEEFDEADBEEFULL, 0xFF);
  uint8_t br_oob1 = h.axi_write(sram_bytes + 8, 0xCAFEBABECAFEBABEULL, 0xFF);
  uint8_t br_oob2 = h.axi_write(0x0FFFFFF8u,    0x123456789ABCDEF0ULL, 0xFF);
  uint64_t after_addr0 = h.axi_read(0x0, 0, 1, 0).data[0];
  CHECK(br_oob0 == 3 && br_oob1 == 3 && br_oob2 == 3 && (after_addr0 == orig_addr0),
        "1.5: OOB writes (>= MAIN_SRAM_KB*1024) return DECERR (2'b11) with ZERO wraparound to 0x0");

  auto r_oob1 = h.axi_read(sram_bytes, 0, 1, 0);
  auto r_oob4 = h.axi_read(sram_bytes, 3, 0, 0);
  bool oob4_ok = (r_oob4.data.size() == 4);
  for (int b = 0; b < 4 && oob4_ok; ++b) {
    if (r_oob4.resp[b] != 3 || r_oob4.last[b] != (b == 3) || r_oob4.fill256_v[b]) oob4_ok = false;
  }
  // Boundary-crossing burst: starts at sram_bytes - 16 (2 valid beats + 2 OOB beats!)
  auto r_cross = h.axi_read(sram_bytes - 16, 3, 0, 0);
  bool cross_ok = (r_cross.data.size() == 4) &&
                  (r_cross.resp[0] == 0 && r_cross.fill256_v[0] && !r_cross.last[0]) &&
                  (r_cross.resp[1] == 0 && r_cross.fill256_v[1] && !r_cross.last[1]) &&
                  (r_cross.resp[2] == 3 && !r_cross.fill256_v[2] && !r_cross.last[2]) &&
                  (r_cross.resp[3] == 3 && !r_cross.fill256_v[3] && r_cross.last[3]);
  CHECK(r_oob1.data.size() == 1 && r_oob1.resp[0] == 3 && !r_oob1.fill256_v[0] && oob4_ok && cross_ok,
        "1.6: OOB reads (ARLEN=0, ARLEN=3, boundary-crossing) return exact DECERR + fill256=0 + exact RLAST");

  // 5. PMU Counter Verification
  uint64_t rd_cnt  = h.dut.pmu_rd_txns_o;
  uint64_t wr_cnt  = h.dut.pmu_wr_txns_o;
  uint64_t oob_cnt = h.dut.pmu_oob_errs_o;
  // Expected: writes = 12 + 2 + 3 = 17, reads = 6 + 1 + 2 + 3 = 12, oob = 3 wr + 3 rd = 6
  h.dut.clear_ctrs_i = 1;
  h.tick();
  h.dut.clear_ctrs_i = 0;
  h.dut.eval();
  CHECK(wr_cnt == 17 && rd_cnt == 12 && oob_cnt == 6 &&
            h.dut.pmu_rd_txns_o == 0 && h.dut.pmu_wr_txns_o == 0 && h.dut.pmu_oob_errs_o == 0,
        "1.7: 64-bit PMUs (pmu_rd_txns, pmu_wr_txns, pmu_oob_errs) exact and clear cleanly");

#ifdef TEST_ASIC_MBIST
  // 6. ICS55 ASIC 16-Macro MBIST Collar Direct March Test (all 16 macros for 64 KiB!)
  bool mbist_ok = true;
  const int num_macros = int(kb / 4u);
  for (int m = 0; m < num_macros; ++m) {
    uint64_t pat = 0x5A0000000000A500ULL ^ (uint64_t(m) << 32) ^ uint64_t(m * 0x1111u);
    h.dut.mbist_en_i        = 1;
    h.dut.mbist_we_i        = 1;
    h.dut.mbist_macro_sel_i = uint8_t(m);
    h.dut.mbist_addr_i      = uint16_t((m * 17) & 0x1FF);
    h.dut.mbist_din_i       = pat;
    h.tick();

    h.dut.mbist_we_i = 0;
    h.tick();
    if (h.dut.mbist_dout_o != pat) mbist_ok = false;
  }
  h.dut.mbist_en_i = 0;
  h.dut.mbist_we_i = 0;
  h.tick();
  // Cross-check Macro 5 (row 1, bank 1 -> line 512 + (5*17), offset bank 1) via AXI read!
  uint32_t m5_line = 512u + uint32_t((5 * 17) & 0x1FF);
  uint32_t m5_off  = m5_line * 32u + 8u;
  uint64_t m5_exp  = 0x5A0000000000A500ULL ^ (5ULL << 32) ^ uint64_t(5 * 0x1111u);
  auto r_m5 = h.axi_read(m5_off, 0, 1, 0);
  CHECK(mbist_ok && r_m5.data.size() == 1 && r_m5.data[0] == m5_exp,
        "1.8: ICS55 ASIC 16-macro MBIST collar march R/W + AXI physical cross-check bit-exact");
#endif

  std::printf("MAIN_SRAM(%uKB) SUMMARY: %d PASS, %d FAIL\n", kb, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}

// ============================================================================
// MODE 2: Dual-CS `tang_xip_cache_prefetch` + `tang_spi_flash` + Flash/PSRAM Models
// ============================================================================
#elif defined(TEST_XIP_PSRAM)
#include "Vtb_v55_xip_psram_wrap.h"

struct XipPsramHarness {
  Vtb_v55_xip_psram_wrap dut;
  SpiMemModel flash;
  SpiMemModel psram;
  bool cs_conflict = false;

  XipPsramHarness() : flash(16u * 1024u * 1024u, false), psram(16u * 1024u * 1024u, true) {
    dut.clk_i           = 0;
    dut.rst_i           = 1;
    dut.clear_ctrs_i    = 0;
    dut.flush_i         = 0;
    dut.s_axi_arvalid_i = 0;
    dut.s_axi_araddr_i  = 0;
    dut.s_axi_arlen_i   = 0;
    dut.s_axi_arid_i    = 0;
    dut.s_axi_rready_i  = 1;
    dut.s_axi_awvalid_i = 0;
    dut.s_axi_awaddr_i  = 0;
    dut.s_axi_awid_i    = 0;
    dut.s_axi_wvalid_i  = 0;
    dut.s_axi_wdata_i   = 0;
    dut.s_axi_wstrb_i   = 0xFF;
    dut.s_axi_bready_i  = 1;
    dut.mmio_wb_cyc_i   = 0;
    dut.mmio_wb_stb_i   = 0;
    dut.mmio_wb_we_i    = 0;
    dut.mmio_wb_adr_i   = 0;
    dut.mmio_wb_dat_i   = 0;
    dut.mmio_wb_sel_i   = 0xFF;
    dut.flash_miso_i    = 1;
    dut.eval();
  }

  void tick() {
    dut.clk_i = 1;
    dut.eval();
    if (!dut.flash_cs_no && !dut.psram_cs_no) cs_conflict = true;
    bool m0 = flash.step(dut.flash_cs_no != 0, dut.flash_sck_o != 0, dut.flash_mosi_o != 0);
    bool m1 = psram.step(dut.psram_cs_no != 0, dut.flash_sck_o != 0, dut.flash_mosi_o != 0);
    dut.flash_miso_i = (!dut.flash_cs_no) ? m0 : (!dut.psram_cs_no ? m1 : 1);
    dut.clk_i = 0;
    dut.eval();
  }

  void reset() {
    dut.rst_i = 1;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst_i = 0;
    dut.eval();
    // Wait out 512-cycle initial tag scrub
    for (int i = 0; i < 520; ++i) tick();
  }

  struct RdOut {
    std::vector<uint64_t> data;
    std::array<uint64_t, 4> fill256{};
    bool fill_v = false;
    uint8_t resp = 0;
    int cycles = 0;
  };

  RdOut axi_read(uint32_t addr25, uint8_t arlen = 0, uint8_t id = 0) {
    RdOut o;
    bool ar_done = false;
    for (int c = 0; c < 4000; ++c) {
      dut.s_axi_arvalid_i = !ar_done ? 1 : 0;
      dut.s_axi_araddr_i  = addr25;
      dut.s_axi_arlen_i   = arlen;
      dut.s_axi_arid_i    = id;
      dut.s_axi_rready_i  = 1;
      dut.eval();
      bool ar_hs = dut.s_axi_arvalid_i && dut.s_axi_arready_o;
      bool r_hs  = dut.s_axi_rvalid_o  && dut.s_axi_rready_i;
      if (r_hs) {
        if (o.data.empty()) {
          o.fill_v = (dut.s_axi_fill256_valid_o != 0);
          for (int k = 0; k < 4; ++k) {
            o.fill256[k] = (uint64_t(dut.s_axi_fill256_data_o[k * 2 + 1]) << 32) |
                           uint64_t(dut.s_axi_fill256_data_o[k * 2]);
          }
        }
        o.data.push_back(dut.s_axi_rdata_o);
        o.resp = dut.s_axi_rresp_o;
      }
      bool done = r_hs && dut.s_axi_rlast_o;
      tick();
      o.cycles = c + 1;
      if (ar_hs) ar_done = true;
      if (done) break;
    }
    dut.s_axi_arvalid_i = 0;
    dut.eval();
    return o;
  }

  uint8_t axi_write(uint32_t addr25, uint64_t data, uint8_t strb = 0xFF, uint8_t id = 1) {
    bool aw_done = false, w_done = false;
    uint8_t resp = 0xFF;
    for (int c = 0; c < 6000; ++c) {
      dut.s_axi_awvalid_i = !aw_done ? 1 : 0;
      dut.s_axi_awaddr_i  = addr25;
      dut.s_axi_awid_i    = id;
      dut.s_axi_wvalid_i  = !w_done ? 1 : 0;
      dut.s_axi_wdata_i   = data;
      dut.s_axi_wstrb_i   = strb;
      dut.s_axi_bready_i  = 1;
      dut.eval();
      bool aw_hs = dut.s_axi_awvalid_i && dut.s_axi_awready_o;
      bool w_hs  = dut.s_axi_wvalid_i  && dut.s_axi_wready_o;
      bool b_hs  = dut.s_axi_bvalid_o  && dut.s_axi_bready_i;
      if (b_hs) resp = dut.s_axi_bresp_o;
      tick();
      if (aw_hs) aw_done = true;
      if (w_hs)  w_done  = true;
      if (b_hs) break;
    }
    dut.s_axi_awvalid_i = 0;
    dut.s_axi_wvalid_i  = 0;
    dut.eval();
    return resp;
  }

  void do_flush() {
    dut.flush_i = 1;
    tick();
    dut.flush_i = 0;
    for (int c = 0; c < 30000; ++c) {
      dut.eval();
      if (!dut.xip_flush_busy_o) break;
      tick();
    }
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== [Track B] Dual-CS XIP Flash (CS0#) + Coherent PSRAM (CS1#) Suite ===\n");

  XipPsramHarness h;
  // Seed Flash CS0# (including > 8 MiB address 0x00A0_0000!) & PSRAM CS1#
  for (uint32_t i = 0; i < 64; ++i) {
    h.flash.write64(0x000000u + i * 8u, 0xF1A5000000000000ULL | i);
    h.flash.write64(0xA00000u + i * 8u, 0xF1A5A00000000000ULL | i);
    h.psram.write64(0x000000u + i * 8u, 0x5A00000000000000ULL | i);
    h.psram.write64(0x800000u + i * 8u, 0x5A80000000000000ULL | i);
    h.psram.write64(0x004020u + i * 8u, 0x5A40000000000000ULL | i);
  }
  h.reset();

  // 1. Flash CS0# 4-beat XIP fetch + 256-bit fill256 + autonomous next-line prefetch hit!
  auto f0 = h.axi_read(0x0000000u, 3, 0); // Line 0 (miss -> triggers prefetch of Line 1!)
  std::array<uint64_t, 4> exp_f0 = {0xF1A5000000000000ULL, 0xF1A5000000000001ULL,
                                    0xF1A5000000000002ULL, 0xF1A5000000000003ULL};
  bool f0_ok = (f0.data.size() == 4 && f0.resp == 0 && f0.fill_v && f0.fill256 == exp_f0);
  for (int k = 0; k < 4 && f0_ok; ++k) if (f0.data[k] != exp_f0[k]) f0_ok = false;

  // Give prefetcher time to finish streaming Line 1 in background
  for (int i = 0; i < 900; ++i) h.tick();
  auto f1 = h.axi_read(0x0000020u, 3, 0); // Line 1 -> MUST be fast prefetch HIT!
  std::array<uint64_t, 4> exp_f1 = {0xF1A5000000000004ULL, 0xF1A5000000000005ULL,
                                    0xF1A5000000000006ULL, 0xF1A5000000000007ULL};
  bool f1_ok = (f1.data.size() == 4 && f1.resp == 0 && f1.fill_v && f1.fill256 == exp_f1 && f1.cycles < 20);
  CHECK(f0_ok && f1_ok && h.dut.pmu_misses_o == 1 && h.dut.pmu_hits_o == 1 &&
            h.dut.pmu_pref_issued_o >= 1 && h.dut.pmu_pref_hits_o == 1,
        "2.1: Flash CS0# ARLEN=3 XIP miss+fill256 + next-line prefetch hit & PMUs exact");

  // 2. High 16 MiB Flash .rodata single-beat read (addr 0x00A0_0008, > 8 MiB!) + Flash write SLVERR
  auto f_hi = h.axi_read(0x0A00008u, 0, 1);
  uint8_t f_wr_resp = h.axi_write(0x0000000u, 0xBAD0BAD0BAD0BAD0ULL, 0xFF, 1);
  auto f0_re = h.axi_read(0x0000000u, 0, 1); // Must still hit intact Flash word 0!
  CHECK(f_hi.data.size() == 1 && f_hi.data[0] == 0xF1A5A00000000001ULL &&
            f_wr_resp == 2 && f0_re.data[0] == exp_f0[0] && h.flash.write_bytes == 0,
        "2.2: High-address (>8 MiB) Flash .rodata read exact + Flash write returns SLVERR w/ zero pollution");

  // 3. Coherent PSRAM CS1# (addr[24]=1 -> 0x100_0000 + off) Read, XIP Fetch, & Write-Allocate + Byte Mask!
  const uint32_t CS1 = 0x1000000u;
  auto p0_rd = h.axi_read(CS1 | 0x000000u, 3, 0); // XIP 4-beat fetch from PSRAM CS1#!
  bool p0_rd_ok = (p0_rd.data.size() == 4 && p0_rd.resp == 0 && p0_rd.fill_v &&
                   p0_rd.data[0] == 0x5A00000000000000ULL && p0_rd.data[3] == 0x5A00000000000003ULL);

  // Write hit to PSRAM line 0 word 1 (+0x08) with partial byte strobe 0x0F, and full word 2 (+0x10)
  uint8_t pw1 = h.axi_write(CS1 | 0x000008u, 0x9988776611223344ULL, 0x0F, 1);
  uint8_t pw2 = h.axi_write(CS1 | 0x000010u, 0xCAFEBABE12345678ULL, 0xFF, 1);
  auto p0_after = h.axi_read(CS1 | 0x000008u, 0, 1);
  // Backing PSRAM MUST still hold original data (write-back cache, zero premature writeback!)
  bool wb_deferred = (h.psram.read64(0x000008u) == 0x5A00000000000001ULL) && (h.dut.pmu_psram_wb_o == 0);
  CHECK(p0_rd_ok && pw1 == 0 && pw2 == 0 && p0_after.data[0] == 0x5A00000011223344ULL && wb_deferred,
        "2.3: PSRAM CS1# XIP fetch + byte-accurate write hit + write-back deferral verified");

  // 4. Dirty 32B Eviction Writeback via 2-Way Conflict Set 0!
  //    Line A = CS1 line 0       (addr 0x000000, set = 0^0 = 0) -- ALREADY DIRTY in Way 0!
  //    Line B = CS1 line 0x40000 (addr 0x800000, set = 0^0 = 0) -- Write-allocate miss into Way 1!
  //    Line C = CS1 line 0x00201 (addr 0x004020, set = 1^1 = 0) -- Evicts LRU dirty Line A -> 32B WB!
  uint8_t pw_b = h.axi_write(CS1 | 0x800000u, 0xBBBBBBBB11112222ULL, 0xFF, 1);
  uint8_t pw_c = h.axi_write(CS1 | 0x004020u, 0xCCCCCCCC33334444ULL, 0xFF, 1);
  bool evict_wb_ok = (pw_b == 0 && pw_c == 0) &&
                     (h.dut.pmu_psram_wb_o == 1) &&
                     (h.psram.read64(0x000000u) == 0x5A00000000000000ULL) &&
                     (h.psram.read64(0x000008u) == 0x5A00000011223344ULL) &&
                     (h.psram.read64(0x000010u) == 0xCAFEBABE12345678ULL) &&
                     (h.psram.read64(0x000018u) == 0x5A00000000000003ULL);
  CHECK(evict_wb_ok,
        "2.4: 2-way set conflict evicts dirty PSRAM line A with bit-exact 32B writeback to CS1# PSRAM");

  // 5. Explicit `flush_i` Coherency (BOTH Way 0 [Line C] and Way 1 [Line B] of Set 0 are DIRTY!)
  //    Also dirty Line D in Set 5 (addr 0x0000A0)!
  uint8_t pw_d = h.axi_write(CS1 | 0x0000A0u, 0xDDDDDDDD55556666ULL, 0xFF, 1);
  h.do_flush();
  bool flush_psram_ok = (pw_d == 0) &&
                        (h.dut.pmu_psram_wb_o == 4) && // 1 eviction + 3 flushed dirty lines!
                        (h.psram.read64(0x800000u) == 0xBBBBBBBB11112222ULL) &&
                        (h.psram.read64(0x004020u) == 0xCCCCCCCC33334444ULL) &&
                        (h.psram.read64(0x0000A0u) == 0xDDDDDDDD55556666ULL);
  // Read back all 3 after flush -> must reload from backing PSRAM cleanly!
  uint64_t m_before = h.dut.pmu_misses_o;
  auto rb_b = h.axi_read(CS1 | 0x800000u, 0, 1);
  auto rb_c = h.axi_read(CS1 | 0x004020u, 0, 1);
  auto rb_d = h.axi_read(CS1 | 0x0000A0u, 0, 1);
  CHECK(flush_psram_ok && (h.dut.pmu_misses_o == m_before + 3) &&
            rb_b.data[0] == 0xBBBBBBBB11112222ULL &&
            rb_c.data[0] == 0xCCCCCCCC33334444ULL &&
            rb_d.data[0] == 0xDDDDDDDD55556666ULL,
        "2.5: Explicit flush_i writes back dual-dirty ways + extra set cleanly & invalidates cache");

  // 6. SPI MMIO (`0x1004_0000`) Yield/Abort During Background Prefetch + Strict CS# Mutual Exclusion!
  auto f_trig = h.axi_read(0x0000100u, 0, 1); // Starts background prefetch of 0x120
  for (int i = 0; i < 15; ++i) h.tick();
  // Issue Wishbone MMIO read of SPI_STATUS (+0x10)
  bool mmio_acked = false;
  for (int c = 0; c < 400; ++c) {
    h.dut.mmio_wb_cyc_i = 1;
    h.dut.mmio_wb_stb_i = 1;
    h.dut.mmio_wb_we_i  = 0;
    h.dut.mmio_wb_adr_i = 0x10;
    h.dut.eval();
    bool accepted = !h.dut.mmio_wb_stall_o;
    h.tick();
    if (accepted) {
      h.dut.mmio_wb_cyc_i = 0;
      h.dut.mmio_wb_stb_i = 0;
      h.dut.eval();
      if (h.dut.mmio_wb_ack_o) { mmio_acked = true; break; }
      h.tick();
      if (h.dut.mmio_wb_ack_o) { mmio_acked = true; break; }
    }
  }
  h.dut.mmio_wb_cyc_i = 0;
  h.dut.mmio_wb_stb_i = 0;
  auto f_post = h.axi_read(0x0000120u, 0, 1);
  CHECK(f_trig.data.size() == 1 && mmio_acked &&
            f_post.data[0] == h.flash.read64(0x120u) && !h.cs_conflict,
        "2.6: SPI MMIO yields/aborts prefetch cleanly + ZERO Flash/PSRAM CS# overlap across all cycles");

  // 7. [P2-1] TEST_P2_1_XIP_PREF_BEAT3_SAMESET:
  //    Drive demand AR to the EXACT same BSRAM set S as an in-flight background prefetch
  //    sweeping across the entire beat-3 xip_ack_i window (both same-set HIT & same-set MISS)!
  //    Verify bit-exact data, zero BSRAM R/W collision ($fatal invariant in RTL), and intact
  //    subsequent access to the prefetched line!
  {
    // XOR set hash: set = ln[8:0] ^ ln[17:9], line = addr[24:5] (32B line).
    // L_trig = 0x020 (addr 0x000400, set 0x20) -> prefetches L_pref = 0x021 (addr 0x000420, set 0x21).
    // L_a    = 0x220 (addr 0x004400, set = 0x20 ^ 1 = 0x21, SAME SET as L_pref, different tag!).
    // L_b    = 0x423 (addr 0x008460, set = 0x23 ^ 2 = 0x21, SAME SET as L_pref, third tag -> miss!).
    const uint32_t A_TRIG = 0x000400u;
    const uint32_t A_PREF = 0x000420u;
    const uint32_t A_LA   = 0x004400u;
    const uint32_t A_LB   = 0x008460u;
    for (uint32_t w = 0; w < 4; ++w) {
      h.flash.write64(A_TRIG + w * 8u, 0xA000100000000000ULL | w);
      h.flash.write64(A_PREF + w * 8u, 0xA000200000000000ULL | w);
      h.flash.write64(A_LA   + w * 8u, 0xA000300000000000ULL | w);
      h.flash.write64(A_LB   + w * 8u, 0xA000400000000000ULL | w);
    }

    // Measure exact cycle count from end of A_TRIG demand miss until beat-3 32nd byte finishes shifting
    // (tang_spi_flash keeps CS0# asserted in continuous XIP streaming mode, so watch flash.read_bytes!).
    h.do_flush();
    (void)h.axi_read(A_TRIG, 0, 1);
    uint64_t rb0 = h.flash.read_bytes;
    int t_beat3  = 0;
    for (int cyc = 1; cyc <= 3000; ++cyc) {
      h.tick();
      if ((h.flash.read_bytes - rb0) >= 32ULL) {
        t_beat3 = cyc;
        break;
      }
    }

    bool p21_hit_ok  = (t_beat3 > 50);
    bool p21_miss_ok = (t_beat3 > 50);
    int  pref_hit_preserved = 0;

    // Sweep arrival offsets around exact beat-3 xip_ack_i (-10 .. +14 cycles):
    //   Case A: Same-set HIT (L_a resident in Way 0, prefetch filling Way 1 of same Set 0x21)
    for (int off = -10; off <= 14 && p21_hit_ok; ++off) {
      h.do_flush();
      auto warm_a = h.axi_read(A_LA, 0, 1); // Populate L_a in Set 0x21 Way 0!
      for (int k = 0; k < 1500; ++k) h.tick(); // Let L_a+1 prefetch settle completely
      (void)h.axi_read(A_TRIG, 0, 1); // Miss on A_TRIG -> launches prefetch of A_PREF (Set 0x21 Way 1!)
      int wait_c = (t_beat3 + off > 1) ? (t_beat3 + off) : 1;
      for (int k = 0; k < wait_c; ++k) h.tick();
      auto dm_a = h.axi_read(A_LA, 3, 0); // Demand AR to SAME SET 0x21 right on beat 3!
      std::array<uint64_t, 4> exp_a = {0xA000300000000000ULL, 0xA000300000000001ULL,
                                       0xA000300000000002ULL, 0xA000300000000003ULL};
      if (warm_a.data.size() != 1 || dm_a.data.size() != 4 || dm_a.resp != 0 ||
          !dm_a.fill_v || dm_a.fill256 != exp_a) {
        std::fprintf(stderr, "  [DBG 2.7A] fail at off=%d t_beat3=%d\n", off, t_beat3);
        p21_hit_ok = false;
        break;
      }
      // Verify prefetched A_PREF returns bit-exact data (and fast hit once beat 3 completed!)
      uint64_t ph_before = h.dut.pmu_pref_hits_o;
      auto chk_p = h.axi_read(A_PREF, 3, 0);
      std::array<uint64_t, 4> exp_p = {0xA000200000000000ULL, 0xA000200000000001ULL,
                                       0xA000200000000002ULL, 0xA000200000000003ULL};
      if (chk_p.data.size() != 4 || chk_p.resp != 0 || !chk_p.fill_v || chk_p.fill256 != exp_p) {
        std::fprintf(stderr, "  [DBG 2.7A pref] fail at off=%d\n", off);
        p21_hit_ok = false;
        break;
      }
      if (h.dut.pmu_pref_hits_o > ph_before) pref_hit_preserved++;
    }

    //   Case B: Same-set MISS (L_b NOT in cache, SAME Set 0x21 arriving right on beat 3!)
    for (int off = -10; off <= 14 && p21_miss_ok; ++off) {
      h.do_flush();
      (void)h.axi_read(A_TRIG, 0, 1); // Launches prefetch of A_PREF (Set 0x21)
      int wait_c = (t_beat3 + off > 1) ? (t_beat3 + off) : 1;
      for (int k = 0; k < wait_c; ++k) h.tick();
      auto dm_b = h.axi_read(A_LB, 3, 0); // Demand MISS to SAME SET 0x21 right on beat 3!
      std::array<uint64_t, 4> exp_b = {0xA000400000000000ULL, 0xA000400000000001ULL,
                                       0xA000400000000002ULL, 0xA000400000000003ULL};
      if (dm_b.data.size() != 4 || dm_b.resp != 0 || !dm_b.fill_v || dm_b.fill256 != exp_b) {
        std::fprintf(stderr, "  [DBG 2.7B] fail at off=%d t_beat3=%d\n", off, t_beat3);
        p21_miss_ok = false;
        break;
      }
      auto chk_p = h.axi_read(A_PREF, 3, 0);
      std::array<uint64_t, 4> exp_p = {0xA000200000000000ULL, 0xA000200000000001ULL,
                                       0xA000200000000002ULL, 0xA000200000000003ULL};
      if (chk_p.data.size() != 4 || chk_p.resp != 0 || !chk_p.fill_v || chk_p.fill256 != exp_p) {
        std::fprintf(stderr, "  [DBG 2.7B pref] fail at off=%d\n", off);
        p21_miss_ok = false;
        break;
      }
    }

    std::printf("  [INFO 2.7] t_beat3=%d cyc, pref_hit_preserved=%d/25 sweep offsets\n",
                t_beat3, pref_hit_preserved);
    CHECK(p21_hit_ok && p21_miss_ok && pref_hit_preserved > 0 && !h.cs_conflict,
          "2.7: [P2-1] TEST_P2_1_XIP_PREF_BEAT3_SAMESET beat-3 sweep (same-set hit & miss, 0 BSRAM R/W collision)");
  }

  std::printf("XIP_PSRAM SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}

// ============================================================================
// MODE 3: Integrated `tang_axi4_smart_hub` (`PIPE_SLAVE=0/1`) + Main SRAM + XIP/PSRAM
// ============================================================================
#elif defined(TEST_HUB_SUBSYS)
#include "Vtb_v55_hub_subsys_wrap.h"

struct HubSubsysHarness {
  Vtb_v55_hub_subsys_wrap dut;
  SpiMemModel flash;
  SpiMemModel psram;
  bool cs_conflict = false;

  HubSubsysHarness() : flash(16u * 1024u * 1024u, false), psram(16u * 1024u * 1024u, true) {
    dut.clk_i        = 0;
    dut.rst_i        = 1;
    dut.clear_ctrs_i = 0;
    dut.xip_flush_i  = 0;
    dut.m0_arvalid_i = 0;
    dut.m0_araddr_i  = 0;
    dut.m0_arlen_i   = 0;
    dut.m0_rready_i  = 1;
    dut.m1_arvalid_i = 0;
    dut.m1_araddr_i  = 0;
    dut.m1_arlen_i   = 0;
    dut.m1_rready_i  = 1;
    dut.m1_awvalid_i = 0;
    dut.m1_awaddr_i  = 0;
    dut.m1_wvalid_i  = 0;
    dut.m1_wdata_i   = 0;
    dut.m1_wstrb_i   = 0xFF;
    dut.m1_wlast_i   = 1;
    dut.m1_bready_i  = 1;
    dut.flash_miso_i = 1;
    dut.eval();
  }

  void tick() {
    dut.clk_i = 1;
    dut.eval();
    if (!dut.flash_cs_no && !dut.psram_cs_no) cs_conflict = true;
    bool m0 = flash.step(dut.flash_cs_no != 0, dut.flash_sck_o != 0, dut.flash_mosi_o != 0);
    bool m1 = psram.step(dut.psram_cs_no != 0, dut.flash_sck_o != 0, dut.flash_mosi_o != 0);
    dut.flash_miso_i = (!dut.flash_cs_no) ? m0 : (!dut.psram_cs_no ? m1 : 1);
    dut.clk_i = 0;
    dut.eval();
  }

  void reset() {
    dut.rst_i = 1;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst_i = 0;
    for (int i = 0; i < 520; ++i) tick();
  }

  uint8_t m1_write(uint64_t addr, uint64_t data, uint8_t strb = 0xFF) {
    bool aw_done = false, w_done = false;
    uint8_t resp = 0xFF;
    for (int c = 0; c < 6000; ++c) {
      dut.m1_awvalid_i = !aw_done ? 1 : 0;
      dut.m1_awaddr_i  = addr;
      dut.m1_wvalid_i  = !w_done ? 1 : 0;
      dut.m1_wdata_i   = data;
      dut.m1_wstrb_i   = strb;
      dut.m1_wlast_i   = 1;
      dut.m1_bready_i  = 1;
      dut.eval();
      bool aw_hs = dut.m1_awvalid_i && dut.m1_awready_o;
      bool w_hs  = dut.m1_wvalid_i  && dut.m1_wready_o;
      bool b_hs  = dut.m1_bvalid_o  && dut.m1_bready_i;
      if (b_hs) resp = dut.m1_bresp_o;
      tick();
      if (aw_hs) aw_done = true;
      if (w_hs)  w_done  = true;
      if (b_hs) break;
    }
    dut.m1_awvalid_i = 0;
    dut.m1_wvalid_i  = 0;
    dut.eval();
    return resp;
  }

  struct MRead {
    std::vector<uint64_t> data;
    std::array<uint64_t, 4> fill256{};
    bool fill_v = false;
    uint8_t resp = 0;
  };

  MRead m1_read(uint64_t addr, uint8_t arlen = 0) {
    MRead r;
    bool ar_done = false;
    for (int c = 0; c < 5000; ++c) {
      dut.m1_arvalid_i = !ar_done ? 1 : 0;
      dut.m1_araddr_i  = addr;
      dut.m1_arlen_i   = arlen;
      dut.m1_rready_i  = 1;
      dut.eval();
      bool ar_hs = dut.m1_arvalid_i && dut.m1_arready_o;
      bool r_hs  = dut.m1_rvalid_o  && dut.m1_rready_i;
      if (r_hs) {
        if (r.data.empty()) {
          r.fill_v = (dut.m1_fill256_valid_o != 0);
          for (int k = 0; k < 4; ++k) {
            r.fill256[k] = (uint64_t(dut.m1_fill256_data_o[k * 2 + 1]) << 32) |
                           uint64_t(dut.m1_fill256_data_o[k * 2]);
          }
        }
        r.data.push_back(dut.m1_rdata_o);
        r.resp = dut.m1_rresp_o;
      }
      bool done = r_hs && dut.m1_rlast_o;
      tick();
      if (ar_hs) ar_done = true;
      if (done) break;
    }
    dut.m1_arvalid_i = 0;
    dut.eval();
    return r;
  }

  MRead m0_read(uint64_t addr, uint8_t arlen = 3) {
    MRead r;
    bool ar_done = false;
    for (int c = 0; c < 5000; ++c) {
      dut.m0_arvalid_i = !ar_done ? 1 : 0;
      dut.m0_araddr_i  = addr;
      dut.m0_arlen_i   = arlen;
      dut.m0_rready_i  = 1;
      dut.eval();
      bool ar_hs = dut.m0_arvalid_i && dut.m0_arready_o;
      bool r_hs  = dut.m0_rvalid_o  && dut.m0_rready_i;
      if (r_hs) {
        r.data.push_back(dut.m0_rdata_o);
        r.resp = dut.m0_rresp_o;
      }
      bool done = r_hs && dut.m0_rlast_o;
      tick();
      if (ar_hs) ar_done = true;
      if (done) break;
    }
    dut.m0_arvalid_i = 0;
    dut.eval();
    return r;
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* tag = (argc > 1) ? argv[1] : "hub";
  std::printf("=== [Track B] Integrated AXI4 SmartHub + Main SRAM + Dual-CS XIP/PSRAM (%s) ===\n", tag);

  HubSubsysHarness h;
  for (uint32_t i = 0; i < 16; ++i) {
    h.flash.write64(0x000000u + i * 8u, 0x2020000000000000ULL | i);
    h.flash.write64(0xB00000u + i * 8u, 0x20B0000000000000ULL | i);
    h.psram.write64(0x000000u + i * 8u, 0x3030000000000000ULL | i);
    h.psram.write64(0xC00000u + i * 8u, 0x30C0000000000000ULL | i);
  }
  h.reset();

  // 1. SLV0 Main SRAM (0x4000_0000): M1 writes 4 words -> M1 ARLEN=3 & M0 ARLEN=3 read + fill256 + OOB DECERR
  std::array<uint64_t, 4> sram_exp = {
      0x4000111122223333ULL, 0x4000444455556666ULL,
      0x4000777788889999ULL, 0x4000AAAABBBBCCCCULL};
  bool s0_wr_ok = true;
  for (int k = 0; k < 4; ++k) {
    if (h.m1_write(0x40000100ULL + k * 8, sram_exp[k], 0xFF) != 0) s0_wr_ok = false;
  }
  auto m1_s0_r4 = h.m1_read(0x40000100ULL, 3);
  auto m0_s0_r4 = h.m0_read(0x40000100ULL, 3);
  auto m1_s0_oob_r = h.m1_read(0x40010000ULL, 0); // >= 64 KiB -> DECERR!
  uint8_t m1_s0_oob_w = h.m1_write(0x40010000ULL, 0xDEADULL, 0xFF);
  CHECK(s0_wr_ok && m1_s0_r4.data.size() == 4 && m1_s0_r4.fill_v && m1_s0_r4.fill256 == sram_exp &&
            m0_s0_r4.data.size() == 4 && m0_s0_r4.data[3] == sram_exp[3] &&
            m1_s0_oob_r.resp == 3 && !m1_s0_oob_r.fill_v && m1_s0_oob_w == 3,
        "3.1: Hub -> SLV0 Main SRAM (M0/M1 ARLEN=3 + m1_fill256 + OOB DECERR) bit-exact");

  // 2. SLV1 Flash CS0# (0x2000_0000..0x20FF_FFFF): M0 fetch, M1 ARLEN=3 + m1_fill256, Flash write -> SLVERR
  std::array<uint64_t, 4> fl_exp = {0x20B0000000000000ULL, 0x20B0000000000001ULL,
                                    0x20B0000000000002ULL, 0x20B0000000000003ULL};
  auto m0_fl = h.m0_read(0x20000000ULL, 3);
  auto m1_fl = h.m1_read(0x20B00000ULL, 3);
  uint8_t fl_w_resp = h.m1_write(0x20000000ULL, 0x12345678ULL, 0xFF);
  CHECK(m0_fl.data.size() == 4 && m0_fl.data[0] == 0x2020000000000000ULL &&
            m1_fl.data.size() == 4 && m1_fl.fill_v && m1_fl.fill256 == fl_exp && fl_w_resp == 2,
        "3.2: Hub -> SLV1 Flash CS0# (0x2000..0x20FF, M1 ARLEN=3 + m1_fill256 + write SLVERR) exact");

  // 3. SLV1 PSRAM CS1# (0x3000_0000..0x30FF_FFFF): M1 R/W (partial wstrb) + M0 XIP fetch + flush writeback!
  uint8_t ps_w0 = h.m1_write(0x30C00000ULL, 0xDEADBEEFCAFEBABEULL, 0xFF);
  uint8_t ps_w1 = h.m1_write(0x30C00008ULL, 0x00000000ABCD1234ULL, 0x0F);
  auto m1_ps = h.m1_read(0x30C00000ULL, 3);
  auto m0_ps = h.m0_read(0x30C00000ULL, 3);
  std::array<uint64_t, 4> ps_exp = {0xDEADBEEFCAFEBABEULL, 0x30C00000ABCD1234ULL,
                                    0x30C0000000000002ULL, 0x30C0000000000003ULL};
  // Flush dirty PSRAM line through XIP$ -> backing PSRAM array!
  h.dut.xip_flush_i = 1;
  h.tick();
  h.dut.xip_flush_i = 0;
  for (int c = 0; c < 30000; ++c) {
    h.dut.eval();
    if (!h.dut.xip_flush_busy_o) break;
    h.tick();
  }
  bool ps_ok = (ps_w0 == 0 && ps_w1 == 0) &&
               (m1_ps.data.size() == 4 && m1_ps.fill_v && m1_ps.fill256 == ps_exp) &&
               (m0_ps.data.size() == 4 && m0_ps.data[0] == ps_exp[0] && m0_ps.data[1] == ps_exp[1]) &&
               (h.dut.xip_pmu_wb_o >= 1) &&
               (h.psram.read64(0xC00000u) == ps_exp[0]) &&
               (h.psram.read64(0xC00008u) == ps_exp[1]) &&
               !h.cs_conflict;
  CHECK(ps_ok, "3.3: Hub -> SLV1 PSRAM CS1# (0x30xx R/W + M0 XIP + m1_fill256 + flush writeback) bit-exact");

  std::printf("HUB_SUBSYS(%s) SUMMARY: %d PASS, %d FAIL\n", tag, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
#endif
