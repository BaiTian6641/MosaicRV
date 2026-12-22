// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v58_hyperpio_co/tb_w15_v58_soc_hyperpio.cpp -- Lake Wingra v5.8
// Suite B: Full `tang_console_138k_soc_top` + HyperPIO v2.1 + Legacy
// Peripheral End-to-End Wire-Level BFM Co-Simulation Harness.
// ============================================================================

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <queue>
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

// ============================================================================
// Reference CRCs (IEEE 802.3 CRC-32 & USB-16 0xA001)
// ============================================================================
static uint32_t crc32_ieee(const uint8_t* data, size_t len) {
  uint32_t c = 0xFFFFFFFFU;
  for (size_t i = 0; i < len; ++i) {
    c ^= uint32_t(data[i]);
    for (int b = 0; b < 8; ++b) {
      c = (c & 1U) ? ((c >> 1) ^ 0xEDB88320U) : (c >> 1);
    }
  }
  return ~c;
}

static uint16_t crc16_usb(const uint8_t* data, size_t len) {
  uint16_t c = 0xFFFFU;
  for (size_t i = 0; i < len; ++i) {
    c ^= uint16_t(data[i]);
    for (int b = 0; b < 8; ++b) {
      c = (c & 1U) ? uint16_t((c >> 1) ^ 0xA001U) : uint16_t(c >> 1);
    }
  }
  return uint16_t(~c);
}

// ============================================================================
// 1. SPI Mode-0 Flash / PSRAM Model (XIP CS0# / CS1#)
// ============================================================================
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
  bool miso_out = true;
  uint64_t read_bytes = 0;

  SpiMemModel(size_t sz, bool wr) : mem(sz, 0xFF), writable(wr) {}

  bool load_file(const char* path) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return false;
    size_t sz = size_t(f.tellg());
    f.seekg(0, std::ios::beg);
    if (sz > mem.size()) return false;
    f.read(reinterpret_cast<char*>(mem.data()), std::streamsize(sz));
    return bool(f);
  }

  bool step(bool cs_n, bool sck, bool mosi) {
    if (cs_n) {
      prev_cs_n = true; prev_sck = sck; bit_cnt = 0; byte_idx = 0;
      cmd = 0; addr = 0; tx_byte = 0xFF; miso_out = true;
      return true;
    }
    if (prev_cs_n && !cs_n) {
      bit_cnt = 0; byte_idx = 0; cmd = 0; addr = 0; rx_byte = 0; tx_byte = 0xFF; miso_out = true;
    }
    bool rise = (!prev_sck && sck);
    bool fall = (prev_sck && !sck);
    if (rise) {
      rx_byte = uint8_t((rx_byte << 1) | (mosi ? 1U : 0U));
      if (++bit_cnt == 8) {
        bit_cnt = 0;
        if (byte_idx == 0) cmd = rx_byte;
        else if (byte_idx == 1) addr = uint32_t(rx_byte) << 16;
        else if (byte_idx == 2) addr |= uint32_t(rx_byte) << 8;
        else if (byte_idx == 3) {
          addr |= uint32_t(rx_byte);
          if (cmd == 0x03) tx_byte = mem[addr % mem.size()];
        } else if (cmd == 0x03) {
          addr = (addr + 1U) & 0x00FFFFFFU;
          read_bytes++;
          tx_byte = mem[addr % mem.size()];
        } else if (cmd == 0x02 && writable) {
          mem[addr % mem.size()] = rx_byte;
          addr = (addr + 1U) & 0x00FFFFFFU;
        }
        byte_idx++;
      }
    }
    if (fall) {
      miso_out = (cmd == 0x03 && byte_idx >= 4) ? (((tx_byte >> (7 - bit_cnt)) & 1U) != 0) : true;
    }
    prev_cs_n = cs_n;
    prev_sck = sck;
    return miso_out;
  }
};

// ============================================================================
// 2. Console UART 8N1 Receiver (monitors SoC `txp` @ SIM_UART_BAUD_DIV)
// ============================================================================
struct ConsoleUartRx {
  int div;
  int st = 0, cnt = 0, bit = 0;
  uint8_t cur = 0, prev = 1;
  uint64_t last_rx_cyc = 0;
  std::string log;

  explicit ConsoleUartRx(int d) : div(d) {}

  void step(uint8_t txp, uint64_t cyc) {
    if (st == 0) {
      if (prev && !txp) { st = 1; cnt = div / 2; }
    } else if (st == 1) {
      if (--cnt <= 0) { st = (!txp) ? 2 : 0; bit = 0; cnt = div; }
    } else if (st == 2) {
      if (--cnt <= 0) {
        cur = uint8_t(((txp & 1U) << 7) | (cur >> 1));
        cnt = div;
        if (++bit == 8) st = 3;
      }
    } else if (st == 3) {
      if (--cnt <= 0) {
        if (txp) {
          char c = char(cur);
          if (c != '\r') {
            log.push_back(c);
            std::putchar(c);
            if (c == '\n') std::fflush(stdout);
          }
          last_rx_cyc = cyc;
        }
        st = 0;
      }
    }
    prev = txp;
  }
};

// ============================================================================
// 3. HyperPIO 10BASE-T Wire-Level Differential Manchester BFM (`uo_out[4:3]`)
// ============================================================================
struct Eth10BaseTBfm {
  bool armed = false;
  bool in_burst = false;
  std::vector<uint8_t> cur_burst;
  std::vector<std::vector<uint8_t>> bursts;

  void step(uint8_t uo_out) {
    if (!armed) return;
    uint8_t td = uint8_t((uo_out >> 3) & 0x3U);
    if (!in_burst) {
      if (td != 0) {
        in_burst = true;
        cur_burst.clear();
        cur_burst.push_back(td);
      }
    } else {
      if (td != 0) {
        cur_burst.push_back(td);
      } else {
        in_burst = false;
        bursts.push_back(cur_burst);
      }
    }
  }
};

// ============================================================================
// 4. HyperPIO Open-Drain I2C Target BFM w/ Exact 37-Cycle SCL Clock-Stretch
// ============================================================================
struct I2cTargetBfm {
  bool armed = false;
  bool target_sda_low = false;
  bool target_scl_low = false;
  uint64_t od_violations = 0;
  uint64_t stretch_cycles_applied = 0;
  std::vector<uint8_t> rx_bytes;
  bool master_nack_seen = false;

  enum State {
    WAIT_START, WAIT_FIRST_FALL,
    RX_WAIT_RISE, RX_WAIT_FALL,
    STRETCH_HOLD,
    ACK_WAIT_RISE, ACK_WAIT_FALL,
    TX_WAIT_RISE, TX_WAIT_FALL,
    MNACK_WAIT_RISE, MNACK_WAIT_FALL,
    DONE
  } st = WAIT_START;

  int tx_phase = 0; // 0=Addr 0xA0, 1=Data 0x5C (stretch!), 2=Addr 0xA1, 3=Read 0xE7, 4=Addr 0xEE (NACK)
  int bit_idx = 0;
  int stretch_rem = 0;
  uint8_t cur_byte = 0;
  uint8_t prev_sda = 1;
  uint8_t prev_scl = 1;

  uint8_t resolve_uio_in(uint8_t uio_oe, uint8_t uio_out) {
    if (!armed) return 0xFFU;
    // Open-drain contention-freedom invariant on every cycle:
    if ((uio_out & 0x03U) != 0U || ((uio_oe & uio_out) & 0x03U) != 0U) {
      od_violations++;
    }
    bool m_sda_low = ((uio_oe & 0x01U) != 0U) && ((uio_out & 0x01U) == 0U);
    bool m_scl_low = ((uio_oe & 0x02U) != 0U) && ((uio_out & 0x02U) == 0U);
    uint8_t sda = (m_sda_low || target_sda_low) ? 0U : 1U;
    uint8_t scl = (m_scl_low || target_scl_low) ? 0U : 1U;
    return uint8_t(0xFCU | (scl << 1) | sda);
  }

  void step(uint8_t uio_in) {
    if (!armed) return;
    uint8_t sda = uio_in & 1U;
    uint8_t scl = (uio_in >> 1) & 1U;
    bool scl_rise = (prev_scl == 0U && scl == 1U);
    bool scl_fall = (prev_scl == 1U && scl == 0U);
    bool start_cond = (prev_sda == 1U && sda == 0U && scl == 1U);

    switch (st) {
      case WAIT_START:
        if (start_cond) st = WAIT_FIRST_FALL;
        break;
      case WAIT_FIRST_FALL:
        if (scl_fall) {
          bit_idx = 0;
          cur_byte = 0;
          st = RX_WAIT_RISE;
        }
        break;
      case RX_WAIT_RISE:
        if (scl_rise) {
          cur_byte = uint8_t((cur_byte << 1) | sda);
          st = RX_WAIT_FALL;
        }
        break;
      case RX_WAIT_FALL:
        if (scl_fall) {
          bit_idx++;
          if (bit_idx == 4 && tx_phase == 1) {
            target_scl_low = true;
            stretch_rem = 37;
            st = STRETCH_HOLD;
          } else if (bit_idx < 8) {
            st = RX_WAIT_RISE;
          } else {
            rx_bytes.push_back(cur_byte);
            // ACK phases 0, 1, 2; NACK phase 4 (0xEE)
            target_sda_low = (tx_phase != 4);
            st = ACK_WAIT_RISE;
          }
        }
        break;
      case STRETCH_HOLD:
        stretch_cycles_applied++;
        if (--stretch_rem <= 0) {
          target_scl_low = false;
          st = RX_WAIT_RISE;
        }
        break;
      case ACK_WAIT_RISE:
        if (scl_rise) st = ACK_WAIT_FALL;
        break;
      case ACK_WAIT_FALL:
        if (scl_fall) {
          target_sda_low = false;
          if (tx_phase == 0) {
            tx_phase = 1; bit_idx = 0; cur_byte = 0; st = RX_WAIT_RISE;
          } else if (tx_phase == 1) {
            tx_phase = 2; st = WAIT_START; // wait Repeated-START
          } else if (tx_phase == 2) {
            tx_phase = 3; bit_idx = 0;
            // Drive MSB of 0xE7 immediately while SCL is low
            target_sda_low = (((0xE7U >> 7) & 1U) == 0U);
            st = TX_WAIT_RISE;
          } else {
            st = DONE;
          }
        }
        break;
      case TX_WAIT_RISE:
        if (scl_rise) st = TX_WAIT_FALL;
        break;
      case TX_WAIT_FALL:
        if (scl_fall) {
          bit_idx++;
          if (bit_idx < 8) {
            target_sda_low = (((0xE7U >> (7 - bit_idx)) & 1U) == 0U);
            st = TX_WAIT_RISE;
          } else {
            target_sda_low = false;
            st = MNACK_WAIT_RISE;
          }
        }
        break;
      case MNACK_WAIT_RISE:
        if (scl_rise) {
          if (sda == 1U) master_nack_seen = true;
          st = MNACK_WAIT_FALL;
        }
        break;
      case MNACK_WAIT_FALL:
        if (scl_fall) {
          tx_phase = 4;
          st = WAIT_START;
        }
        break;
      case DONE:
        break;
    }
    prev_sda = sda;
    prev_scl = scl;
  }
};

// ============================================================================
// 5. HyperPIO Full-Duplex UART BFM (drives ui_in[4] w/ +-2% drift; samples uo_out[5])
// ============================================================================
struct HyperPioUartBfm {
  std::queue<uint8_t> tx_bits_q;
  int rx_st = 0, rx_cnt = 0, rx_bit = 0;
  uint8_t rx_cur = 0, rx_prev = 1;
  bool rx_armed = false;
  std::vector<uint8_t> rx_bytes;

  void enqueue_tx_frame(const std::vector<uint8_t>& bytes) {
    // 20 clks/bit nominal with alternating +-2% baud drift (matching HyperPIO-TT test)
    static const int d_slow[10] = {20, 21, 20, 21, 20, 20, 21, 20, 21, 22};
    static const int d_fast[10] = {19, 20, 19, 20, 20, 19, 20, 19, 20, 22};
    for (int i = 0; i < 30; ++i) tx_bits_q.push(1U); // idle preamble
    for (size_t idx = 0; idx < bytes.size(); ++idx) {
      const int* d = (idx & 1U) ? d_slow : d_fast;
      uint8_t b = bytes[idx];
      int bits[10] = {0, (b>>0)&1, (b>>1)&1, (b>>2)&1, (b>>3)&1,
                         (b>>4)&1, (b>>5)&1, (b>>6)&1, (b>>7)&1, 1};
      for (int k = 0; k < 10; ++k) {
        for (int c = 0; c < d[k]; ++c) tx_bits_q.push(uint8_t(bits[k]));
      }
    }
  }

  uint8_t next_tx_bit() {
    if (tx_bits_q.empty()) return 1U;
    uint8_t b = tx_bits_q.front();
    tx_bits_q.pop();
    return b;
  }

  void step_rx(uint8_t uo_out) {
    if (!rx_armed) return;
    uint8_t tx = (uo_out >> 5) & 1U;
    if (rx_st == 0) {
      if (rx_prev && !tx) { rx_st = 1; rx_cnt = 10; }
    } else if (rx_st == 1) {
      if (--rx_cnt <= 0) { rx_st = (!tx) ? 2 : 0; rx_bit = 0; rx_cnt = 20; }
    } else if (rx_st == 2) {
      if (--rx_cnt <= 0) {
        rx_cur = uint8_t((tx << 7) | (rx_cur >> 1));
        rx_cnt = 20;
        if (++rx_bit == 8) rx_st = 3;
      }
    } else if (rx_st == 3) {
      if (--rx_cnt <= 0) {
        if (tx) rx_bytes.push_back(rx_cur);
        rx_st = 0;
      }
    }
    rx_prev = tx;
  }
};

// ============================================================================
// 6. HyperPIO USB-LS 1.5 Mbps Wire Sampler (`uio[1:0]`, 40 clks/UI)
// ============================================================================
struct UsbLsWireBfm {
  bool armed = false;
  int st = 0; // 0=wait_K, 1=sample
  int cnt = 0;
  std::vector<std::pair<uint8_t, uint8_t>> uis;

  uint8_t resolve_uio_in(uint8_t uio_oe, uint8_t uio_out) {
    if ((uio_oe & 0x03U) == 0x03U) return uint8_t(0xFCU | (uio_out & 0x03U));
    return uint8_t(0xFCU | 0x01U); // LS Idle J (D-=1, D+=0)
  }

  void step(uint8_t uio_in) {
    if (!armed) return;
    uint8_t v = uio_in & 0x03U;
    if (st == 0) {
      if (v == 0x02U) { // first K (D-=0, D+=1)
        st = 1;
        cnt = 20;
      }
    } else if (st == 1) {
      if (--cnt <= 0) {
        uint8_t dm = v & 1U;
        uint8_t dp = (v >> 1) & 1U;
        uis.push_back({dm, dp});
        size_t n = uis.size();
        if ((n >= 3 && uis[n-3] == std::make_pair<uint8_t,uint8_t>(0,0) &&
             uis[n-2] == std::make_pair<uint8_t,uint8_t>(0,0) && dm == 1 && dp == 0) ||
            n >= 80) {
          st = 2;
        } else {
          cnt = 40;
        }
      }
    }
  }
};

// ============================================================================
// 7. Legacy Peripheral Wire-Level BFMs: ST7735S LCD, WS2812 RGB, USB-CDC FS
// ============================================================================
struct St7735sWireBfm {
  uint8_t prev_sck = 0;
  int bit_cnt = 0;
  uint8_t cur_byte = 0;
  uint8_t cur_cmd = 0;
  bool slpout = false, colmod = false, dispon = false, ramwr = false;
  std::vector<uint8_t> ramwr_bytes;

  void step(uint8_t sck, uint8_t rst_n, uint8_t dc, uint8_t sda, uint8_t cs_n) {
    if (!rst_n || cs_n) { bit_cnt = 0; prev_sck = sck; return; }
    if (!prev_sck && sck) {
      cur_byte = uint8_t((cur_byte << 1) | (sda & 1U));
      if (++bit_cnt == 8) {
        bit_cnt = 0;
        if (!dc) {
          cur_cmd = cur_byte;
          if (cur_cmd == 0x11) slpout = true;
          if (cur_cmd == 0x29) dispon = true;
          ramwr = (cur_cmd == 0x2C);
        } else {
          if (cur_cmd == 0x3A && cur_byte == 0x05) colmod = true;
          else if (ramwr) ramwr_bytes.push_back(cur_byte);
        }
      }
    }
    prev_sck = sck;
  }
};

struct Ws2812WireBfm {
  // At CLK_HZ = 12.5 MHz (80 ns/cyc): T0H=5 (400ns), T1H=10 (800ns), BIT=16, RST=400
  uint8_t prev = 0;
  uint32_t hi_cyc = 0, lo_cyc = 0;
  uint64_t shift48 = 0;
  int bits = 0;
  uint32_t timing_errs = 0;
  uint32_t frames = 0;
  uint32_t last_led0 = 0, last_led1 = 0;

  void step(uint8_t dout) {
    if (dout) {
      if (!prev) { hi_cyc = 1; lo_cyc = 0; }
      else hi_cyc++;
    } else {
      if (prev) {
        if (hi_cyc >= 3 && hi_cyc <= 7) {
          shift48 = (shift48 << 1) | 0ULL; bits++;
        } else if (hi_cyc >= 8 && hi_cyc <= 13) {
          shift48 = (shift48 << 1) | 1ULL; bits++;
        } else {
          timing_errs++;
        }
        lo_cyc = 1; hi_cyc = 0;
      } else {
        lo_cyc++;
        if (bits == 48 && lo_cyc >= 350) {
          last_led0 = uint32_t((shift48 >> 24) & 0xFFFFFFU);
          last_led1 = uint32_t(shift48 & 0xFFFFFFU);
          frames++;
          bits = 0; shift48 = 0;
        }
      }
    }
    prev = dout;
  }
};

struct UsbFsHostBfm {
  bool host_oe = false;
  uint8_t host_dp = 1, host_dn = 0;
  std::queue<uint8_t> drive_q;

  static uint8_t crc5(uint16_t d11) {
    uint8_t c = 0x1F;
    for (int i = 0; i < 11; ++i) {
      uint8_t inv = ((d11 >> i) & 1U) ^ ((c >> 4) & 1U);
      c = uint8_t(((c << 1) & 0x1F) ^ (inv ? 0x05 : 0x00));
    }
    uint8_t out = 0;
    for (int i = 0; i < 5; ++i) if (!((c >> (4 - i)) & 1U)) out |= uint8_t(1U << i);
    return out;
  }
  static uint16_t crc16(const std::vector<uint8_t>& p) {
    uint16_t c = 0xFFFF;
    for (uint8_t b : p) {
      for (int i = 0; i < 8; ++i) {
        uint8_t inv = ((b >> i) & 1U) ^ ((c >> 15) & 1U);
        c = uint16_t((c << 1) ^ (inv ? 0x8005 : 0x0000));
      }
    }
    uint16_t out = 0;
    for (int i = 0; i < 16; ++i) if (!((c >> (15 - i)) & 1U)) out |= uint16_t(1U << i);
    return out;
  }
  void push_sym(uint8_t sym, int cyc) { for (int i = 0; i < cyc; ++i) drive_q.push(sym); }
  void enqueue_pkt(const std::vector<uint8_t>& raw) {
    bool j = true; int ones = 0;
    auto emit = [&](uint8_t b, bool stf) {
      if (b == 0) { j = !j; ones = 0; push_sym(j ? 2 : 1, 4); }
      else {
        ones++; push_sym(j ? 2 : 1, 4);
        if (stf && ones == 6) { j = !j; ones = 0; push_sym(j ? 2 : 1, 4); }
      }
    };
    for (int i = 0; i < 7; ++i) emit(0, false);
    emit(1, false); ones = 1;
    for (uint8_t b : raw) for (int i = 0; i < 8; ++i) emit((b >> i) & 1U, true);
    push_sym(0, 8); push_sym(2, 4); push_sym(3, 1);
  }
  void enqueue_token(uint8_t pid, uint8_t addr, uint8_t ep) {
    uint16_t f = uint16_t((addr & 0x7FU) | ((ep & 0x0FU) << 7));
    uint16_t w = uint16_t(f | (uint16_t(crc5(f)) << 11));
    enqueue_pkt({pid, uint8_t(w & 0xFFU), uint8_t((w >> 8) & 0xFFU)});
  }
  void enqueue_data(uint8_t pid, const std::vector<uint8_t>& pay) {
    std::vector<uint8_t> pkt = {pid};
    pkt.insert(pkt.end(), pay.begin(), pay.end());
    uint16_t c16 = crc16(pay);
    pkt.push_back(uint8_t(c16 & 0xFFU));
    pkt.push_back(uint8_t((c16 >> 8) & 0xFFU));
    enqueue_pkt(pkt);
  }
  void enqueue_enum_and_bulk_out() {
    // Bus reset (SE0 160 cyc + idle 80 cyc)
    push_sym(0, 160); push_sym(3, 80);
    // SET_ADDRESS(5): SETUP(0,0) + DATA0(00 05 05 00 00 00 00 00) -> wait ACK -> IN(0,0) -> ACK
    enqueue_token(0x2DU, 0, 0); push_sym(3, 16);
    enqueue_data(0xC3U, {0x00, 0x05, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00}); push_sym(3, 180);
    enqueue_token(0x69U, 0, 0); push_sym(3, 260);
    enqueue_pkt({0xD2U}); push_sym(3, 180);
    // SET_CONFIGURATION(1): SETUP(5,0) + DATA0(00 09 01 00 00 00 00 00) -> IN(5,0) -> ACK
    enqueue_token(0x2DU, 5, 0); push_sym(3, 16);
    enqueue_data(0xC3U, {0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00}); push_sym(3, 180);
    enqueue_token(0x69U, 5, 0); push_sym(3, 260);
    enqueue_pkt({0xD2U}); push_sym(3, 180);
    // EP1 BULK OUT to addr 5 ep 1: "OK\n"
    enqueue_token(0xE1U, 5, 1); push_sym(3, 16);
    enqueue_data(0xC3U, {'O', 'K', '\n'}); push_sym(3, 200);
  }
  void step() {
    if (!drive_q.empty()) {
      uint8_t s = drive_q.front(); drive_q.pop();
      if (s == 3) { host_oe = false; host_dp = 1; host_dn = 0; }
      else { host_oe = true; host_dp = (s == 2) ? 1 : 0; host_dn = (s == 1) ? 1 : 0; }
    } else {
      host_oe = false; host_dp = 1; host_dn = 0;
    }
  }
};

static bool has_line_with(const std::string& log, const std::vector<std::string>& needles) {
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
  const char* flash_bin = (argc >= 2) ? argv[1] : "/tmp/v58_verif_sys/v58_hyperpio_co/fw_v58_hyperpio_co.bin";
  const char* json_out  = (argc >= 3) ? argv[2] : nullptr;

  SpiMemModel flash(16 * 1024 * 1024, false);
  SpiMemModel psram(16 * 1024 * 1024, true);
  if (!flash.load_file(flash_bin)) {
    std::fprintf(stderr, "FATAL: failed to load Suite B Flash XIP image: %s\n", flash_bin);
    return 2;
  }

  Vtang_console_138k_soc_top dut;
  ConsoleUartRx  con_uart(SIM_UART_BAUD_DIV);
  Eth10BaseTBfm  eth_bfm;
  I2cTargetBfm   i2c_bfm;
  HyperPioUartBfm hpio_uart;
  UsbLsWireBfm   usbls_bfm;
  St7735sWireBfm lcd_bfm;
  Ws2812WireBfm  ws_bfm;
  UsbFsHostBfm   usb_host;

  dut.sys_clk         = 0;
  dut.sim_usb_clk_48m = 0;
  dut.sim_ext_rst     = 1;
  dut.btn_a_n         = 1;
  dut.btn_b_n         = 1;
  dut.rxp             = 1;
  dut.flash_miso      = 1;
  dut.usb_dp          = 1;
  dut.usb_dn          = 0;
  dut.hpio_ui_in_i    = 0x10; // ui_in[4] UART RX idle high
  dut.hpio_uio_in_i   = 0xFF;
  dut.soc_ext_irq_i   = 0;
  dut.eval();

  bool rst_hpio_safe = true;
  uint64_t cyc = 0;
  int btn_a_hold = 0;
  enum Phase { PH_INIT, PH_B1_ETH, PH_B2_I2C, PH_B3_UART, PH_B4_USBLS, PH_B4_CONC } phase = PH_INIT;

  auto step_cycle = [&]() {
    // Resolve external pad inputs before rising edge
    if (phase == PH_B2_I2C) {
      dut.hpio_uio_in_i = i2c_bfm.resolve_uio_in(dut.hpio_uio_oe_o, dut.hpio_uio_out_o);
    } else if (phase == PH_B4_USBLS) {
      dut.hpio_uio_in_i = usbls_bfm.resolve_uio_in(dut.hpio_uio_oe_o, dut.hpio_uio_out_o);
    } else {
      dut.hpio_uio_in_i = 0xFFU;
    }

    uint8_t rx_bit = (phase == PH_B3_UART) ? hpio_uart.next_tx_bit() : 1U;
    dut.hpio_ui_in_i = uint8_t((rx_bit & 1U) << 4);

    if (btn_a_hold > 0) { dut.btn_a_n = 0; btn_a_hold--; }
    else                { dut.btn_a_n = 1; }

    usb_host.step();
    if (usb_host.host_oe) {
      dut.usb_dp = usb_host.host_dp;
      dut.usb_dn = usb_host.host_dn;
    } else {
      dut.usb_dp = dut.usb_dp__en ? dut.usb_dp__out : 1;
      dut.usb_dn = dut.usb_dn__en ? dut.usb_dn__out : 0;
    }

    dut.sys_clk         = 1;
    dut.sim_usb_clk_48m = 1;
    dut.eval();

    if (dut.sim_ext_rst) {
      if (dut.hpio_uio_oe_o != 0 || dut.hpio_uio_out_o != 0 || dut.hpio_uo_out_o != 0) {
        rst_hpio_safe = false;
      }
    }

    bool m_fl = flash.step(dut.flash_cs_n != 0, dut.flash_sck != 0, dut.flash_mosi != 0);
    bool m_ps = psram.step(dut.psram_cs_n != 0, dut.flash_sck != 0, dut.flash_mosi != 0);
    dut.flash_miso = (m_fl && m_ps) ? 1 : 0;

    con_uart.step(dut.txp, cyc);
    eth_bfm.step(dut.hpio_uo_out_o);
    if (phase == PH_B2_I2C) i2c_bfm.step(dut.hpio_uio_in_i);
    if (phase == PH_B3_UART) hpio_uart.step_rx(dut.hpio_uo_out_o);
    if (phase == PH_B4_USBLS) usbls_bfm.step(dut.hpio_uio_in_i);
    lcd_bfm.step(dut.lcd_sck, dut.lcd_rst_n, dut.lcd_dc, dut.lcd_sda, dut.lcd_cs_n);
    ws_bfm.step(dut.ws2812_dout);

    dut.sys_clk         = 0;
    dut.sim_usb_clk_48m = 0;
    dut.eval();
    ++cyc;
  };

  for (int i = 0; i < 16; ++i) step_cycle();
  dut.sim_ext_rst = 0;

  // Build 24-byte industrial telemetry frame for B3:
  //   [0..1]=0x5A,0xA5 (LE u16 0xA55A), [2]=0x11 (UDP), [3]=0x00, [4..5]=0x88,0x13 (LE u16 0x1388),
  //   [6..7]=0x00,0x00, [8..23]=8x int16_t sensor samples {10, -20, 35, 100, -50, 77, 12, 40}
  const int16_t b3_samples[8] = {10, -20, 35, 100, -50, 77, 12, 40};
  int64_t exp_vpu_sum = 0;
  std::vector<uint8_t> b3_frame = {0x5A, 0xA5, 0x11, 0x00, 0x88, 0x13, 0x00, 0x00};
  for (int i = 0; i < 8; ++i) {
    uint16_t u = uint16_t(b3_samples[i]);
    b3_frame.push_back(uint8_t(u & 0xFFU));
    b3_frame.push_back(uint8_t((u >> 8) & 0xFFU));
    exp_vpu_sum += int16_t(b3_samples[i] * 3 + 7);
  }

  bool saw_b1 = false, saw_b2 = false, saw_b3 = false, saw_b4_usb = false, saw_b4_conc = false;
  bool done = false;
  const uint64_t max_cyc = 3000000ULL;

  while (cyc < max_cyc) {
    step_cycle();
    if ((cyc & 0x7FULL) == 0ULL) {
      if (!saw_b1 && con_uart.log.find("[B1_ETH_START]") != std::string::npos) {
        saw_b1 = true; phase = PH_B1_ETH; eth_bfm.armed = true;
      }
      if (!saw_b2 && con_uart.log.find("[B2_I2C_START]") != std::string::npos) {
        saw_b2 = true; eth_bfm.armed = false; phase = PH_B2_I2C; i2c_bfm.armed = true;
      }
      if (!saw_b3 && con_uart.log.find("[B3_UART_ARMED]") != std::string::npos) {
        saw_b3 = true; i2c_bfm.armed = false; phase = PH_B3_UART;
        hpio_uart.rx_armed = true;
        hpio_uart.enqueue_tx_frame(b3_frame);
      }
      if (!saw_b4_usb && con_uart.log.find("[B4_USBLS_START]") != std::string::npos) {
        saw_b4_usb = true; hpio_uart.rx_armed = false; phase = PH_B4_USBLS;
        usbls_bfm.armed = true;
      }
      if (!saw_b4_conc && con_uart.log.find("[B4_CONCURRENT_START]") != std::string::npos) {
        saw_b4_conc = true; usbls_bfm.armed = false; phase = PH_B4_CONC;
        btn_a_hold = 64;
        usb_host.enqueue_enum_and_bulk_out();
      }
      size_t p = con_uart.log.find("[V58_B_DONE]");
      if (p != std::string::npos && con_uart.log.find('\n', p) != std::string::npos) {
        for (int k = 0; k < 400; ++k) step_cycle();
        done = true;
        break;
      }
    }
  }

  std::printf("\n==========================================================================\n");
  std::printf(" Lake Wingra v5.8 Suite B Full-SoC HyperPIO Co-Sim Verification (cyc=%llu)\n",
              (unsigned long long)cyc);
  std::printf("==========================================================================\n");

  CHECK(done, "Firmware reached [V58_B_DONE] cleanly over real NS16550A UART");
  CHECK(rst_hpio_safe, "HyperPIO reset safety: uio_oe=0, uio_out=0, uo_out=0 throughout reset");

  // Firmware self-check receipts
  const char* fw_chks[] = {
    "B0_SOC_HPIO_IDS", "B0_NS16550_LOOPBACK", "B0_HPIO_DMEM_READBACK",
    "B1_HPIO_IMEM_READBACK", "B1_ETH_10BASET_TX_STREAMED",
    "B2_I2C_STRETCH_SR_READ", "B2_I2C_NACK_DETECT",
    "B3_EBPF_PACK_ACTIVE", "B3_HPIO_UART_RX_PLIC_IRQ",
    "B3_EBPF_XDP_FILTER", "B3_VPU128_INT16_DSP", "B3_LCD_DMA_PLIC_IRQ",
    "B4_HPIO_USBLS_TX_STREAMED", "B4_HPIO_PINMASK_CONFLICT_W1C",
    "B4_GPIO_BTN_PLIC_IRQ", "B4_USB_CDC_CONCURRENT_RX", "B4_ZERO_BUS_ERR_DEADLOCK"
  };
  for (const char* c : fw_chks) {
    std::string msg = std::string("FW Check PASS: ") + c;
    CHECK(has_line_with(con_uart.log, {"[V58_B_CHK]", std::string("name=") + c, "status=PASS"}), msg.c_str());
  }
  CHECK(has_line_with(con_uart.log, {"[V58_B_DONE]", "fail=0"}), "Firmware summary reported fail=0");

  // Wire-Level B1: 10BASE-T Manchester NLP + 60B ARP + HW CRC-32-IEEE FCS + 0 jitter
  bool eth_nlp_ok = false, eth_manch_ok = false, eth_fcs_ok = false;
  uint32_t eth_rx_fcs = 0, eth_exp_fcs = 0;
  uint32_t eth_jitter_errs = 0;
  if (eth_bfm.bursts.size() >= 2) {
    const auto& nlp = eth_bfm.bursts[0];
    eth_nlp_ok = (nlp.size() == 6);
    for (uint8_t v : nlp) if (v != 1U) eth_nlp_ok = false;

    const auto& frm = eth_bfm.bursts[1];
    const size_t total_bits = 72U * 8U; // 576 bits
    if (frm.size() == total_bits * 6U + 16U) {
      std::vector<uint8_t> bits(total_bits, 0);
      bool ok_m = true;
      for (size_t b = 0; b < total_bits; ++b) {
        uint8_t a0 = frm[b*6+0], a1 = frm[b*6+1], a2 = frm[b*6+2];
        uint8_t c0 = frm[b*6+3], c1 = frm[b*6+4], c2 = frm[b*6+5];
        if (!(a0 == a1 && a1 == a2 && c0 == c1 && c1 == c2)) { ok_m = false; eth_jitter_errs++; }
        if (a0 == 2U && c0 == 1U) bits[b] = 1U;
        else if (a0 == 1U && c0 == 2U) bits[b] = 0U;
        else { ok_m = false; eth_jitter_errs++; }
      }
      for (size_t k = 0; k < 16U; ++k) if (frm[total_bits * 6U + k] != 1U) ok_m = false;
      eth_manch_ok = ok_m;

      std::vector<uint8_t> bytes(72U, 0);
      for (size_t k = 0; k < 72U; ++k) {
        uint8_t v = 0;
        for (int j = 0; j < 8; ++j) v |= uint8_t(bits[k * 8U + j] << j);
        bytes[k] = v;
      }
      bool pre_ok = (bytes[7] == 0xD5U);
      for (int k = 0; k < 7; ++k) if (bytes[k] != 0x55U) pre_ok = false;
      eth_exp_fcs = crc32_ieee(&bytes[8], 60U);
      eth_rx_fcs = uint32_t(bytes[68]) | (uint32_t(bytes[69]) << 8) |
                   (uint32_t(bytes[70]) << 16) | (uint32_t(bytes[71]) << 24);
      eth_fcs_ok = pre_ok && (eth_rx_fcs == eth_exp_fcs);
    }
  }
  CHECK(eth_nlp_ok, "Wire B1: 10BASE-T Clause 14 NLP exact 6 clocks TD+=1/TD-=0");
  CHECK(eth_manch_ok && eth_jitter_errs == 0U, "Wire B1: 10BASE-T 576-bit Manchester + 16-clk TP_IDL (0 bit jitter)");
  CHECK(eth_fcs_ok, "Wire B1: 10BASE-T Hardware CRC-32-IEEE FCS bit-exact match on wire");

  // Wire-Level B2: Open-Drain I2C + 37-cycle SCL clock-stretch + zero push-pull contention
  bool i2c_wire_ok = (i2c_bfm.rx_bytes == std::vector<uint8_t>({0xA0, 0x5C, 0xA1, 0xEE})) &&
                     i2c_bfm.master_nack_seen && (i2c_bfm.stretch_cycles_applied == 37ULL);
  CHECK(i2c_bfm.od_violations == 0ULL, "Wire B2: Open-Drain contention-freedom (uio_oe & uio_out == 0 on ALL cycles)");
  CHECK(i2c_wire_ok, "Wire B2: I2C Target BFM saw [0xA0,0x5C,0xA1,0xEE] w/ exact 37-cycle SCL stretch & Master NACK");

  // Wire-Level B3: HyperPIO UART TX echo, ST7735S LCD DMA SPI wire, WS2812 RGB, GPIO PMOD LEDs
  bool hpio_tx_ok = (hpio_uart.rx_bytes.size() == 4U &&
                     hpio_uart.rx_bytes[0] == 'O' && hpio_uart.rx_bytes[1] == 'K' &&
                     hpio_uart.rx_bytes[2] == uint8_t(exp_vpu_sum & 0xFFU) &&
                     hpio_uart.rx_bytes[3] == uint8_t((exp_vpu_sum >> 8) & 0xFFU));
  CHECK(hpio_tx_ok, "Wire B3: HyperPIO SM0 UART TX emitted exact closed-loop 'OK' + VPU DSP digest");
  CHECK(lcd_bfm.slpout && lcd_bfm.colmod && lcd_bfm.dispon && lcd_bfm.ramwr_bytes.size() == 64U,
        "Wire B3: ST7735S SPI LCD BFM received init + 64B RGB565 DMA tile");
  CHECK(ws_bfm.frames >= 1U && ws_bfm.timing_errs == 0U &&
        ws_bfm.last_led0 == 0x400000U && ws_bfm.last_led1 == 0x200040U,
        "Wire B3: WS2812B NZR wire decoded exact 48b GRB (0x400000, 0x200040) w/ 0 timing errors");
  CHECK(dut.pmod_led == 0xA5U, "Wire B3: GPIO PMOD1 LEDs drove exact 0xA5");

  // Wire-Level B4: HyperPIO USB-LS 1.5 Mbps bit-stuffed DATA0 + HW CRC-16-USB decode
  bool usbls_wire_ok = false;
  if (!usbls_bfm.uis.empty()) {
    uint8_t prev_dm = 1;
    std::vector<uint8_t> raw_bits;
    bool saw_se0 = false;
    for (auto [dm, dp] : usbls_bfm.uis) {
      if (dm == 0 && dp == 0) { saw_se0 = true; break; }
      if (dm == dp) break;
      raw_bits.push_back((dm == prev_dm) ? 1U : 0U);
      prev_dm = dm;
    }
    if (saw_se0 && raw_bits.size() >= 16U) {
      uint8_t sync = 0, pid = 0;
      for (int i = 0; i < 8; ++i) sync |= uint8_t(raw_bits[i] << i);
      for (int i = 0; i < 8; ++i) pid  |= uint8_t(raw_bits[8 + i] << i);
      std::vector<uint8_t> destuff;
      int ones = 0;
      size_t idx = 16;
      bool stuff_ok = true;
      int stuffed_cnt = 0;
      while (idx < raw_bits.size()) {
        uint8_t b = raw_bits[idx++];
        destuff.push_back(b);
        if (b == 1U) {
          if (++ones == 6) {
            if (idx >= raw_bits.size() || raw_bits[idx] != 0U) { stuff_ok = false; break; }
            idx++; ones = 0; stuffed_cnt++;
          }
        } else ones = 0;
      }
      if (stuff_ok && stuffed_cnt >= 1 && destuff.size() == 48U) {
        uint8_t bs[6] = {0};
        for (int k = 0; k < 6; ++k) for (int i = 0; i < 8; ++i) bs[k] |= uint8_t(destuff[k*8+i] << i);
        const uint8_t exp_pay[4] = {0xFF, 0x83, 0x55, 0xA6};
        uint16_t rx_crc = uint16_t(bs[4] | (uint16_t(bs[5]) << 8));
        uint16_t exp_crc = crc16_usb(exp_pay, 4U);
        usbls_wire_ok = (sync == 0x80U && pid == 0xC3U &&
                         std::memcmp(bs, exp_pay, 4U) == 0 && rx_crc == exp_crc);
      }
    }
  }
  CHECK(usbls_wire_ok, "Wire B4: HyperPIO USB-LS 1.5 Mbps DATA0 bit-stuffing + HW CRC-16-USB + SE0 exact");

  std::printf("SUMMARY [V58_SUITE_B_SOC_HYPERPIO]: %d PASS, %d FAIL (cyc=%llu, eth_fcs=0x%08x)\n",
              g_pass, g_fail, (unsigned long long)cyc, eth_rx_fcs);

  if (json_out) {
    std::ofstream jf(json_out);
    if (jf) {
      jf << "{\n"
         << "  \"suite\": \"tb_w15_v58_soc_hyperpio\",\n"
         << "  \"pass\": " << g_pass << ",\n"
         << "  \"fail\": " << g_fail << ",\n"
         << "  \"cycles\": " << cyc << ",\n"
         << "  \"flash_xip_read_bytes\": " << flash.read_bytes << ",\n"
         << "  \"eth_10baset_fcs_hex\": \"0x" << std::hex << eth_rx_fcs << std::dec << "\",\n"
         << "  \"eth_10baset_jitter_errors\": " << eth_jitter_errs << ",\n"
         << "  \"i2c_open_drain_violations\": " << i2c_bfm.od_violations << ",\n"
         << "  \"i2c_scl_stretch_cycles\": " << i2c_bfm.stretch_cycles_applied << ",\n"
         << "  \"closed_loop_vpu_dsp_sum\": " << exp_vpu_sum << ",\n"
         << "  \"st7735s_dma_bytes\": " << lcd_bfm.ramwr_bytes.size() << ",\n"
         << "  \"ws2812_frames\": " << ws_bfm.frames << ",\n"
         << "  \"ws2812_timing_errors\": " << ws_bfm.timing_errs << "\n"
         << "}\n";
    }
  }

  return (g_fail == 0) ? 0 : 1;
}
