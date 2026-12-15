// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/tb_v55_soc_mmu_sram_xip.cpp -- Gate 2 End-to-End W1.5 v5.5 MCU SoC
// Directed + Cache Hit-Rate Sweep Verilator Co-Simulation Testbench.
//
// Instantiates `tang_console_138k_soc_top` (`USE_ONCHIP_MAIN_SRAM=1,
// MAIN_SRAM_KB=64, MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1|0, TANG_DUAL_CS_PSRAM`)
// wired to:
//   1. Behavioral 16 MiB SPI Mode-0 External XIP Flash (`CS0#` -> `flash_cs_n`, RO)
//   2. Behavioral 16 MiB SPI Mode-0 External QSPI PSRAM (`CS1#` -> `psram_cs_n`, RW)
//   3. Behavioral 8N1 UART Receiver (`txp`, `UART_BAUD_DIV=16`)
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "verilated.h"
#include "Vtang_console_138k_soc_top.h"
#include "Vtang_console_138k_soc_top___024root.h"

#ifndef SIM_UART_BAUD_DIV
#define SIM_UART_BAUD_DIV 16
#endif

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg)                                                      \
  do {                                                                        \
    if (cond) {                                                               \
      ++g_pass;                                                               \
      std::printf("  [PASS] %s\n", (msg));                                    \
    } else {                                                                  \
      ++g_fail;                                                               \
      std::fprintf(stderr, "  [FAIL] %s (line %d)\n", (msg), __LINE__);       \
    }                                                                         \
  } while (0)

// Behavioral SPI Mode-0 Device Model (16 MiB, 0x03 Read & optional 0x02 Write)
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

  bool load_file(const char* path, size_t offset = 0) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    f.seekg(0, std::ios::end);
    size_t sz = size_t(f.tellg());
    f.seekg(0, std::ios::beg);
    if (offset + sz > mem.size()) return false;
    f.read(reinterpret_cast<char*>(mem.data() + offset), std::streamsize(sz));
    return bool(f);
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

// Behavioral 8N1 UART Receiver (exact edge-triggered model from tb_tang_console_demo.cpp)
struct UartRx {
  int baud_div;
  int state = 0; // 0=idle, 1=start_mid, 2=data, 3=stop
  int cnt = 0;
  int bit = 0;
  uint8_t cur = 0;
  uint8_t prev = 1;
  uint64_t last_rx_cyc = 0;
  std::string log;

  explicit UartRx(int div) : baud_div(div) {}

  void step(uint8_t txp, uint64_t cyc) {
    if (state == 0) {
      if (prev && !txp) {
        state = 1;
        cnt   = baud_div / 2;
      }
    } else if (state == 1) {
      if (--cnt <= 0) {
        state = (!txp) ? 2 : 0;
        bit   = 0;
        cnt   = baud_div;
      }
    } else if (state == 2) {
      if (--cnt <= 0) {
        cur = uint8_t(((txp & 1u) << 7) | (cur >> 1));
        cnt = baud_div;
        if (++bit == 8) state = 3;
      }
    } else if (state == 3) {
      if (--cnt <= 0) {
        if (txp) {
          char c = static_cast<char>(cur);
          if (c != '\r') {
            log.push_back(c);
            std::putchar(c);
            std::fflush(stdout);
          }
          last_rx_cyc = cyc;
        }
        state = 0;
      }
    }
    prev = txp;
  }
};

static bool has_line_with_all(const std::string& log, const std::vector<std::string>& needles) {
  size_t pos = 0;
  while (pos < log.size()) {
    size_t nl = log.find('\n', pos);
    std::string line = (nl == std::string::npos) ? log.substr(pos) : log.substr(pos, nl - pos);
    bool ok = true;
    for (const auto& n : needles) {
      if (line.find(n) == std::string::npos) { ok = false; break; }
    }
    if (ok) return true;
    if (nl == std::string::npos) break;
    pos = nl + 1;
  }
  return false;
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* flash_bin = (argc >= 2) ? argv[1] : "build/v55_soc/fw_v55_soc_verify.bin";
  const char* tag_name  = (argc >= 3) ? argv[2] : "V55_SOC_MMU_SRAM_XIP";

  SpiMemModel flash(16 * 1024 * 1024, false);
  SpiMemModel psram(16 * 1024 * 1024, true);
  if (!flash.load_file(flash_bin, 0)) {
    std::fprintf(stderr, "FATAL: failed to load Flash XIP image: %s\n", flash_bin);
    return 2;
  }

  Vtang_console_138k_soc_top dut;
  UartRx uart(SIM_UART_BAUD_DIV);

  dut.sys_clk         = 0;
  dut.sim_usb_clk_48m = 0;
  dut.sim_ext_rst     = 1;
  dut.btn_a_n         = 1;
  dut.btn_b_n         = 1;
  dut.rxp             = 1;
  dut.flash_miso      = 1;
  dut.usb_dp          = 1;
  dut.usb_dn          = 0;
  dut.eval();

  uint64_t cyc = 0;
  uint64_t cs_mutex_violations = 0;

  auto step_cycle = [&]() {
    dut.sys_clk = 1;
    dut.sim_usb_clk_48m = 1;
    dut.eval();

    bool fl_cs_n = (dut.flash_cs_n != 0);
    bool ps_cs_n = (dut.psram_cs_n != 0);
    if (!fl_cs_n && !ps_cs_n) cs_mutex_violations++;
    bool m_fl = flash.step(fl_cs_n, dut.flash_sck != 0, dut.flash_mosi != 0);
    bool m_ps = psram.step(ps_cs_n, dut.flash_sck != 0, dut.flash_mosi != 0);
    dut.flash_miso = (m_fl && m_ps) ? 1 : 0;
    uart.step(dut.txp, cyc);

    dut.sys_clk = 0;
    dut.sim_usb_clk_48m = 0;
    dut.eval();
    ++cyc;
  };

  for (int i = 0; i < 16; ++i) step_cycle();
  dut.sim_ext_rst = 0;

  const uint64_t max_cyc = 80000000ULL;
  uint64_t next_dbg_cyc = 2000000ULL;
  bool done = false;
  while (cyc < max_cyc) {
    step_cycle();
    if (cyc == next_dbg_cyc) {
      next_dbg_cyc += 2000000ULL;
      if (cyc - uart.last_rx_cyc > 6000000ULL) {
        auto* r = dut.rootp;
        std::fprintf(stderr,
          "[TIMEOUT_DBG cyc=%llu] pc=%llx cur_pc=%llx mcause=%llu mepc=%llx mtval=%llx cpu_st=%u lsu_st=%u xip_st=%u spi_st=%u\n",
          (unsigned long long)cyc,
          (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__pc_q,
          (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__cur_pc_q,
          (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mcause_q,
          (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mepc_q,
          (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mtval_q,
          (unsigned)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__st_q,
          (unsigned)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_lsu_1p5__DOT__lsu_st_q,
          (unsigned)r->tang_console_138k_soc_top__DOT__u_xip_cache__DOT__st_q,
          (unsigned)r->tang_console_138k_soc_top__DOT__u_spi_flash__DOT__xip_st_q);
        if (cyc - uart.last_rx_cyc > 12000000ULL) break;
      }
    }
    if ((cyc & 0x3FFULL) == 0ULL) {
      size_t p = uart.log.find("[V55_SOC_DONE]");
      if (p != std::string::npos && uart.log.find('\n', p) != std::string::npos) {
        // Drain trailing UART characters
        for (int k = 0; k < 2000; ++k) step_cycle();
        done = true;
        break;
      }
    }
  }

  std::printf("\n==========================================================================\n");
  std::printf(" %s Verification Checks (cyc=%llu)\n", tag_name, (unsigned long long)cyc);
  std::printf("   SPI Flash CS0# : read_bytes=%llu, write_bytes=%llu\n",
              (unsigned long long)flash.read_bytes, (unsigned long long)flash.write_bytes);
  std::printf("   SPI PSRAM CS1# : read_bytes=%llu, write_bytes=%llu\n",
              (unsigned long long)psram.read_bytes, (unsigned long long)psram.write_bytes);
  std::printf("   CS# Mutex Errs : %llu\n", (unsigned long long)cs_mutex_violations);
  std::printf("==========================================================================\n");

  CHECK(done, "Firmware reached [V55_SOC_DONE] cleanly over real UART");
  CHECK(cs_mutex_violations == 0ULL, "CS0# Flash & CS1# PSRAM strict mutual exclusion (0 violations)");
  CHECK(flash.read_bytes > 1024ULL && flash.write_bytes == 0ULL,
        "External SPI Flash CS0# served real XIP instructions & stayed strictly RO");
  CHECK(psram.write_bytes > 1024ULL && psram.read_bytes > 1024ULL,
        "External SPI PSRAM CS1# received real dirty writebacks & served cold reloads");

  const char* req_checks[] = {
    "SOC_CFG_REG",
    "T0_SRAM64_OOB_DECERR",
    "T0_FLASH_WR_SLVERR",
    "T1_SV39_4K_2M_SRAM_PSRAM",
    "T2_SUM_MXR_MPRV",
    "T3_SVADE_AD_AND_WX",
    "T4_SVPBMT_NC_IO_BYPASS",
    "T5_PMP_ENFORCE_1_5_7",
    "T6_THUMB2_XIP_FIXED_VA_RELOC",
    "T7A_WASM_SPLIT_96K_SRAM_PSRAM",
    "T7B_WASM_66B_OOB_ZERO_ALLOC",
    "T7C_WASM_SV39_GUARD_ZERO_TRANSIENT"
  };
  for (const char* cname : req_checks) {
    std::string msg = std::string("Directed SoC Check PASS: ") + cname;
    CHECK(has_line_with_all(uart.log, {"[V55_CHK]", std::string("name=") + cname, "status=PASS"}), msg.c_str());
  }

  CHECK(has_line_with_all(uart.log, {"[V55_SOC_DONE]", "fail=0"}),
        "Firmware self-check summary reported fail=0");

  // Verify all 11 sweep rows (5 Bare + 6 Sv39) completed with status=PASS
  const std::pair<const char*, const char*> req_sweeps[] = {
    {"bare", "1KiB_sram"}, {"bare", "8KiB_sram"}, {"bare", "12KiB_sram"},
    {"bare", "32KiB_sram"}, {"bare", "96KiB_psram"},
    {"sv39", "1KiB_sram"}, {"sv39", "8KiB_sram"}, {"sv39", "12KiB_sram"},
    {"sv39", "32KiB_sram"}, {"sv39", "96KiB_split"}, {"sv39", "96KiB_psram"}
  };
  int sweep_ok = 0;
  for (const auto& sw : req_sweeps) {
    if (has_line_with_all(uart.log, {"[SWEEP_ROW]", std::string("mode=") + sw.first,
                                     std::string("label=") + sw.second, "status=PASS"})) {
      sweep_ok++;
    }
  }
  CHECK(sweep_ok == 11, "All 11/11 Cache Hit-Rate & Latency Sweep rows completed with status=PASS");

  std::printf("SUMMARY [%s]: %d PASS, %d FAIL\n", tag_name, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
