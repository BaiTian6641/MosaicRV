// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/arm7_vm_bench/tb_v55_arm7_vm_bench.cpp -- Verilator Co-Simulation
// Harness for Bare-Metal ARMv7-M / Thumb-2 Software Interpreter VM executing
// exact frozen CoreMark 1.0 & Dhrystone 2.2 binaries on Frozen W1.5 v5.5 RTL
// (3c8a630a, 1024-UOC, MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1, L2_LAT=5).
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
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
  const char* flash_bin = (argc >= 2) ? argv[1] : "/tmp/w15_arm7_vm_build/fw_v55_arm7_vm_bench.bin";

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

  const uint64_t max_cyc = 300000000ULL;
  uint64_t next_dbg = 5000000ULL;
  uint64_t last_instret = 0;
  uint64_t stall_checks = 0;
  bool done = false;
  while (cyc < max_cyc) {
    step_cycle();
    if (cyc == next_dbg) {
      next_dbg += 5000000ULL;
      auto* r = dut.rootp;
      uint64_t ir = r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__minstret_q;
      std::fprintf(stderr,
        "[ARM7_VM_PROGRESS cyc=%llu] ir=%llu mcause=%llu mepc=%llx\n",
        (unsigned long long)cyc,
        (unsigned long long)ir,
        (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mcause_q,
        (unsigned long long)r->tang_console_138k_soc_top__DOT__u_cpu__DOT__u_csr_pmu_trap__DOT__mepc_q);
      std::fflush(stderr);
      if (ir == last_instret) {
        if (++stall_checks >= 2) {
          std::fprintf(stderr, "[ARM7_VM_DEADLOCK cyc=%llu ir=%llu]\n",
                       (unsigned long long)cyc, (unsigned long long)ir);
          break;
        }
      } else {
        last_instret = ir;
        stall_checks = 0;
      }
    }
    if ((cyc & 0x3FFULL) == 0ULL) {
      size_t p = uart.log.find("[V55_ARM7_VM_DONE]");
      if (p != std::string::npos && uart.log.find('\n', p) != std::string::npos) {
        for (int k = 0; k < 2000; ++k) step_cycle();
        done = true;
        break;
      }
    }
  }

  std::printf("\n==========================================================================\n");
  std::printf(" W1.5 v5.5 (1024-UOC) ARMv7-M / Thumb-2 SW VM Benchmark (cyc=%llu)\n",
              (unsigned long long)cyc);
  std::printf("==========================================================================\n");

  CHECK(done, "Reached [V55_ARM7_VM_DONE] cleanly over real UART");
  CHECK(has_line_with_all(uart.log, {"[V55_ARM7_VM_DONE]", "pass=4", "fail=0"}),
        "All 4/4 ARMv7-M SW VM benchmark runs (Bare + Sv39, CoreMark + Dhrystone) PASSED");
  CHECK(has_line_with_all(uart.log, {"[V55_ARM7_VM_ROW]", "mode=bare", "bench=coremark", "sig=0xE9F5E7141FD78E3A", "guest_insns=325194", "status=PASS"}),
        "bare / coremark / arm7_thumb2_sw_vm exact 0xE9F5E7141FD78E3A (325194 insns) PASS");
  CHECK(has_line_with_all(uart.log, {"[V55_ARM7_VM_ROW]", "mode=bare", "bench=dhrystone", "sig=0x6B705F33111484FF", "guest_insns=159806", "status=PASS"}),
        "bare / dhrystone / arm7_thumb2_sw_vm exact 0x6B705F33111484FF (159806 insns) PASS");
  CHECK(has_line_with_all(uart.log, {"[V55_ARM7_VM_ROW]", "mode=sv39", "bench=coremark", "sig=0xE9F5E7141FD78E3A", "guest_insns=325194", "status=PASS"}),
        "sv39 / coremark / arm7_thumb2_sw_vm exact 0xE9F5E7141FD78E3A (325194 insns) PASS");
  CHECK(has_line_with_all(uart.log, {"[V55_ARM7_VM_ROW]", "mode=sv39", "bench=dhrystone", "sig=0x6B705F33111484FF", "guest_insns=159806", "status=PASS"}),
        "sv39 / dhrystone / arm7_thumb2_sw_vm exact 0x6B705F33111484FF (159806 insns) PASS");

  std::printf("SUMMARY [V55_ARM7_VM_BENCH]: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
