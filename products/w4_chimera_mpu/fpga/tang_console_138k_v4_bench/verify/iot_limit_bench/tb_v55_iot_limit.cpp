// SPDX-License-Identifier: Apache-2.0
// Verilator Co-Simulation Harness for W1.5 v5.5 IoT Architectural Limit Suite
// Runs on frozen 3c8a630a Vtang_console_138k_soc_top (1024-UOC 24 KiB,
// MMU=1, PMP=1, L1D=1, L2_LAT=5, SIM_DDR_LATENCY=1, 16 MiB DDR3).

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

struct SpiFlashModel {
  std::vector<uint8_t> mem;
  bool prev_sck = false, prev_cs_n = true, miso_out = true;
  int bit_cnt = 0, byte_idx = 0;
  uint8_t rx_byte = 0, cmd = 0, tx_byte = 0xFF;
  uint32_t addr = 0;

  explicit SpiFlashModel(size_t sz) : mem(sz, 0xFF) {}
  bool load_file(const char* path) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    f.seekg(0, std::ios::end);
    size_t sz = size_t(f.tellg());
    f.seekg(0, std::ios::beg);
    if (sz > mem.size()) return false;
    f.read(reinterpret_cast<char*>(mem.data()), std::streamsize(sz));
    return bool(f);
  }
  bool step(bool cs_n, bool sck, bool mosi) {
    if (cs_n) {
      prev_cs_n = true; prev_sck = sck;
      bit_cnt = 0; byte_idx = 0; cmd = 0; addr = 0;
      tx_byte = 0xFF; miso_out = true;
      return true;
    }
    if (prev_cs_n && !cs_n) {
      bit_cnt = 0; byte_idx = 0; cmd = 0; addr = 0;
      rx_byte = 0; tx_byte = 0xFF; miso_out = true;
    }
    bool rise = (!prev_sck && sck);
    bool fall = (prev_sck && !sck);
    if (rise) {
      rx_byte = uint8_t((rx_byte << 1) | (mosi ? 1u : 0u));
      if (++bit_cnt == 8) {
        bit_cnt = 0;
        if (byte_idx == 0) cmd = rx_byte;
        else if (byte_idx == 1) addr = uint32_t(rx_byte) << 16;
        else if (byte_idx == 2) addr |= uint32_t(rx_byte) << 8;
        else if (byte_idx == 3) {
          addr |= uint32_t(rx_byte);
          if (cmd == 0x03) tx_byte = mem[addr % mem.size()];
        } else if (cmd == 0x03) {
          addr = (addr + 1u) & 0x00FFFFFFu;
          tx_byte = mem[addr % mem.size()];
        }
        byte_idx++;
      }
    }
    if (fall) {
      miso_out = (cmd == 0x03 && byte_idx >= 4) ? (((tx_byte >> (7 - bit_cnt)) & 1u) != 0) : true;
    }
    prev_cs_n = cs_n; prev_sck = sck;
    return miso_out;
  }
};

struct UartRx {
  int baud_div;
  int state = 0, cnt = 0, bit = 0;
  uint8_t cur = 0, prev = 1;
  uint64_t last_rx_cyc = 0;
  std::string log;

  explicit UartRx(int div) : baud_div(div) {}
  void step(uint8_t txp, uint64_t cyc) {
    if (state == 0) {
      if (prev && !txp) { state = 1; cnt = baud_div / 2; }
    } else if (state == 1) {
      if (--cnt <= 0) { state = (!txp) ? 2 : 0; bit = 0; cnt = baud_div; }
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
          if (c != '\r') { log.push_back(c); std::putchar(c); std::fflush(stdout); }
          last_rx_cyc = cyc;
        }
        state = 0;
      }
    }
    prev = txp;
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 2) {
    std::fprintf(stderr, "Usage: %s <flash.bin> [done_marker] [max_cyc] [idle_limit]\n", argv[0]);
    return 2;
  }
  const char* flash_bin   = argv[1];
  const char* done_marker = (argc >= 3) ? argv[2] : "[V55_IOT_DONE]";
  uint64_t max_cyc        = (argc >= 4) ? std::strtoull(argv[3], nullptr, 10) : 500000000ULL;
  uint64_t idle_limit     = (argc >= 5) ? std::strtoull(argv[4], nullptr, 10) : 100000000ULL;

  SpiFlashModel flash(16 * 1024 * 1024);
  if (!flash.load_file(flash_bin)) {
    std::fprintf(stderr, "FATAL: cannot load %s\n", flash_bin);
    return 2;
  }

  Vtang_console_138k_soc_top dut;
  UartRx uart(SIM_UART_BAUD_DIV);

  dut.sys_clk = 0; dut.sim_usb_clk_48m = 0; dut.sim_ext_rst = 1;
  dut.btn_a_n = 1; dut.btn_b_n = 1; dut.rxp = 1; dut.flash_miso = 1;
  dut.usb_dp = 1; dut.usb_dn = 0;
  dut.eval();

  uint64_t cyc = 0;
  auto step_cycle = [&]() {
    dut.sys_clk = 1; dut.sim_usb_clk_48m = 1; dut.eval();
    dut.flash_miso = flash.step(dut.flash_cs_n != 0, dut.flash_sck != 0, dut.flash_mosi != 0) ? 1 : 0;
    uart.step(dut.txp, cyc);
    dut.sys_clk = 0; dut.sim_usb_clk_48m = 0; dut.eval();
    ++cyc;
  };

  for (int i = 0; i < 16; ++i) step_cycle();
  dut.sim_ext_rst = 0;

  uint64_t next_dbg = 10000000ULL;
  uint64_t last_instret = 0;
  int stall_cnt = 0;
  bool done = false;
  while (cyc < max_cyc) {
    step_cycle();
    if (cyc == next_dbg) {
      next_dbg += 10000000ULL;
      auto* r = dut.rootp;
      uint64_t ir = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__minstret_q;
      std::fprintf(stderr,
        "[SIM_HB cyc=%llu] ir=%llu pc=%llx mcause=%llx mepc=%llx mtval=%llx idle=%llu\n",
        (unsigned long long)cyc,
        (unsigned long long)ir,
        (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__pc_q,
        (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mcause_q,
        (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mepc_q,
        (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mtval_q,
        (unsigned long long)(cyc - uart.last_rx_cyc));
      std::fflush(stderr);
      if (ir == last_instret) {
        if (++stall_cnt >= 2) {
          std::fprintf(stderr, "[SIM_DEADLOCK cyc=%llu ir=%llu]\n",
                       (unsigned long long)cyc, (unsigned long long)ir);
          break;
        }
      } else {
        last_instret = ir;
        stall_cnt = 0;
      }
      if (cyc - uart.last_rx_cyc > idle_limit) {
        std::fprintf(stderr, "[SIM_TIMEOUT] exceeded idle_limit=%llu\n", (unsigned long long)idle_limit);
        break;
      }
    }
    if ((cyc & 0x3FFULL) == 0ULL) {
      size_t p = uart.log.find(done_marker);
      if (p != std::string::npos && uart.log.find('\n', p) != std::string::npos) {
        for (int k = 0; k < 2000; ++k) step_cycle();
        done = true;
        break;
      }
    }
  }

  std::fprintf(stderr, "[SIM_EXIT] done=%d total_cyc=%llu\n", done ? 1 : 0, (unsigned long long)cyc);
  if (!done) return 1;
  if (uart.log.find("fail=0") == std::string::npos) return 1;
  return 0;
}
