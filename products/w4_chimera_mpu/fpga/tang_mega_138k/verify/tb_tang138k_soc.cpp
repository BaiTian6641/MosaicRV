// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_tang138k_soc.cpp -- Live Full-SoC Verilator Serial UART + Hardware Wasm
// Testbench for Sipeed Tang Mega 138K (`tang138k_soc_top`).
//
// Instantiates the complete `tang138k_soc_top` (canonical
// `w4_chimera_mpu_wishbone_top` + 64 KiB Gowin 1RW BSRAM preloaded from
// `fw/boot_monitor.hex` + 115200 8N1 UART + Wave 14A Chimera v2 Hardware Wasm
// MMIO + GPIO/LEDs + DDR3 shim):
//   * Decodes REAL 8N1 serial UART frames bit-by-bit off `txp` (pin U15)
//   * Transmits REAL 8N1 serial UART frames bit-by-bit into `rxp` (pin V14)
//   * Verifies boot banner, Zacas+Ztso CSR 0x7C1 self-test, live Hardware Wasm
//     Stack-RAT folding + OOB bounds-guard trap telemetry, LED transitions,
//     and interactive UART commands (`h`, `i`, `w`, `b`, `z`, `e`).
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include "Vtang138k_soc_top.h"

namespace {

#ifndef SIM_UART_BAUD_DIV
#define SIM_UART_BAUD_DIV 16
#endif

constexpr uint32_t kBaudDiv = SIM_UART_BAUD_DIV;
constexpr uint64_t kMaxCycles = 1500000;

// Bit-accurate 8N1 UART receiver monitoring DUT's `txp` output pin (U15)
class UartRxMonitor {
 public:
  void Step(uint8_t tx_pin) {
    switch (state_) {
      case IDLE:
        if (prev_ == 1 && tx_pin == 0) {
          state_ = START;
          cnt_ = (kBaudDiv / 2) - 1;
        }
        break;
      case START:
        if (cnt_ > 0) {
          --cnt_;
        } else {
          if (tx_pin == 0) {
            state_ = DATA;
            bit_idx_ = 0;
            byte_ = 0;
            cnt_ = kBaudDiv - 1;
          } else {
            state_ = IDLE;
          }
        }
        break;
      case DATA:
        if (cnt_ > 0) {
          --cnt_;
        } else {
          byte_ |= static_cast<uint8_t>((tx_pin & 1u) << bit_idx_);
          cnt_ = kBaudDiv - 1;
          if (++bit_idx_ == 8) {
            state_ = STOP;
          }
        }
        break;
      case STOP:
        if (cnt_ > 0) {
          --cnt_;
        } else {
          if (tx_pin == 1) {
            rx_log_.push_back(static_cast<char>(byte_));
            ++rx_bytes_;
          } else {
            ++framing_errors_;
          }
          state_ = IDLE;
        }
        break;
    }
    prev_ = tx_pin;
  }

  const std::string& log() const { return rx_log_; }
  uint64_t bytes() const { return rx_bytes_; }
  uint64_t framing_errors() const { return framing_errors_; }

 private:
  enum State { IDLE, START, DATA, STOP };
  State state_ = IDLE;
  uint8_t prev_ = 1;
  uint32_t cnt_ = 0;
  uint32_t bit_idx_ = 0;
  uint8_t byte_ = 0;
  uint64_t rx_bytes_ = 0;
  uint64_t framing_errors_ = 0;
  std::string rx_log_;
};

// Bit-accurate 8N1 UART transmitter driving DUT's `rxp` input pin (V14)
class UartTxDriver {
 public:
  void SendString(const std::string& s) {
    for (char c : s) {
      queue_.push_back(static_cast<uint8_t>(c));
    }
  }

  bool Busy() const { return active_ || !queue_.empty(); }

  uint8_t Step() {
    if (!active_) {
      if (queue_.empty()) {
        return 1;
      }
      const uint8_t b = queue_.front();
      queue_.pop_front();
      // 1 start bit (0), 8 data bits LSB-first, 2 idle/stop bits (1)
      frame_ = (0x3u << 9) | (static_cast<uint32_t>(b) << 1) | 0u;
      bits_left_ = 11;
      cnt_ = kBaudDiv - 1;
      active_ = true;
    }
    const uint8_t out = static_cast<uint8_t>(frame_ & 1u);
    if (cnt_ > 0) {
      --cnt_;
    } else {
      frame_ >>= 1;
      --bits_left_;
      if (bits_left_ == 0) {
        active_ = false;
      } else {
        cnt_ = kBaudDiv - 1;
      }
    }
    return out;
  }

 private:
  std::deque<uint8_t> queue_;
  bool active_ = false;
  uint32_t frame_ = 0x7FFu;
  uint32_t bits_left_ = 0;
  uint32_t cnt_ = 0;
};

struct InteractiveStep {
  std::string cmd;
  std::string expect;
  std::string name;
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  auto dut = std::make_unique<Vtang138k_soc_top>();
  UartRxMonitor rx_mon;
  UartTxDriver  tx_drv;

  dut->sys_clk   = 0;
  dut->sys_rst_n = 0;
  dut->rxp       = 1;
  dut->Key_in    = 0x3;

  // Interactive UART commands to exercise after boot prompt "> " appears
  const std::vector<InteractiveStep> steps = {
      {"h",        "CMD: h=help i=info w=wasm b=bench z=ztso e=echo", "help"},
      {"i",        "INFO id=0x5431333857344D50",                      "info"},
      {"w",        "WASM PASS folds=8 oob_trap=1 parse=2",            "wasm"},
      {"b",        "BENCH PASS sum=0x",                               "bench"},
      {"z",        "ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK",              "ztso"},
      {"eHi138K\r","ECHO: Hi138K",                                    "echo"},
  };

  size_t step_idx = 0;
  size_t search_pos = 0;
  bool boot_prompt_seen = false;
  bool waiting_response = false;
  uint8_t led_changes = 0;
  uint8_t last_leds = 0;
  uint8_t saw_led_pass = 0;
  uint64_t cyc = 0;

  for (; cyc < kMaxCycles; ++cyc) {
    const bool in_reset = (cyc < 10);
    dut->sys_rst_n = in_reset ? 0 : 1;
    dut->rxp       = in_reset ? 1 : tx_drv.Step();

    dut->sys_clk = 1;
    dut->eval();
    dut->sys_clk = 0;
    dut->eval();

    if (!in_reset) {
      rx_mon.Step(dut->txp);
      if (dut->LEDs != last_leds) {
        ++led_changes;
        last_leds = dut->LEDs;
      }
      if ((dut->LEDs & 0x7Fu) == 0x55u) {
        saw_led_pass = 1;
      }

      const std::string& log = rx_mon.log();
      if (!boot_prompt_seen) {
        const size_t p = log.find("> ", search_pos);
        if (p != std::string::npos) {
          boot_prompt_seen = true;
          search_pos = p + 2;
        }
      } else if (step_idx < steps.size()) {
        if (!waiting_response && !tx_drv.Busy()) {
          tx_drv.SendString(steps[step_idx].cmd);
          waiting_response = true;
        } else if (waiting_response) {
          const size_t p = log.find("> ", search_pos);
          if (p != std::string::npos) {
            const std::string reply = log.substr(search_pos, p - search_pos);
            if (reply.find(steps[step_idx].expect) == std::string::npos) {
              std::fprintf(stderr, "FAIL [cmd '%s']: expected '%s', got:\n%s\n",
                           steps[step_idx].name.c_str(),
                           steps[step_idx].expect.c_str(),
                           reply.c_str());
              return 1;
            }
            search_pos = p + 2;
            waiting_response = false;
            ++step_idx;
            if (step_idx == steps.size()) {
              break;
            }
          }
        }
      }
    }
  }

  const std::string& full_log = rx_mon.log();
  std::printf("--- Tang Mega 138K Live Serial UART Capture (%llu bytes, %llu cycles) ---\n%s\n"
              "--- End UART Capture ---\n",
              static_cast<unsigned long long>(rx_mon.bytes()),
              static_cast<unsigned long long>(cyc),
              full_log.c_str());

  bool pass = true;
  auto require = [&](const std::string& needle, const char* label) {
    if (full_log.find(needle) == std::string::npos) {
      std::fprintf(stderr, "FAIL [%s]: missing expected UART string '%s'\n", label, needle.c_str());
      pass = false;
    }
  };

  require("MosaicRV W4-Chimera-MPU | Tang Mega 138K Bare-Metal UART+Wasm Monitor", "banner");
  require("ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK", "boot_ztso_zacas");
  require("WASM PASS folds=8 oob_trap=1 parse=2", "boot_wasm_hw");

  if (!boot_prompt_seen || step_idx != steps.size()) {
    std::fprintf(stderr, "FAIL: completed %zu/%zu interactive UART commands within %llu cycles\n",
                 step_idx, steps.size(), static_cast<unsigned long long>(cyc));
    pass = false;
  }
  if (rx_mon.framing_errors() != 0) {
    std::fprintf(stderr, "FAIL: UART framing errors = %llu\n",
                 static_cast<unsigned long long>(rx_mon.framing_errors()));
    pass = false;
  }
  if (led_changes < 3 || !saw_led_pass) {
    std::fprintf(stderr, "FAIL: LED activity check failed (changes=%u saw_0x55=%u final=0x%02x)\n",
                 led_changes, saw_led_pass, dut->LEDs);
    pass = false;
  }

  if (!pass) return 1;

  std::printf(
      "PASS [tang138k_soc_top]: cycles=%llu uart_bytes=%llu framing_err=0 "
      "interactive_cmds=%zu/%zu led_changes=%u final_leds=0x%02x\n",
      static_cast<unsigned long long>(cyc),
      static_cast<unsigned long long>(rx_mon.bytes()),
      step_idx, steps.size(), led_changes, dut->LEDs);
  return 0;
}
