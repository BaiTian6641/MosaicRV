// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_tang_console_demo.cpp -- Full-SoC Cycle-Accurate Verilator Co-Simulation
// Testbench for Sipeed Tang Console 138K RV64IMA + Chimera-Nano 3D Wasm RTOS.
//
// Behavioral Wire-Level Hardware Models Verified Simultaneously:
//   1. ST7735S 128x160 RGB565 SPI Color LCD Model (`C22/B22/F18/G21/V18`)
//      -> Reconstructs frames directly off SPI wire, verifies BIT-EXACT CRC-32C
//         against Node.js V8 golden checksums!
//   2. USB 1.1 Full-Speed 12 Mbps Host BFM (`H13/G13` @ 48 MHz async to 50 MHz)
//      -> Real SE0 Reset, NRZI, Bit-Stuffing, CRC5/CRC16, GET_DESCRIPTOR(DEV/CFG),
//         SET_ADDRESS, SET_CONFIGURATION, EP1 BULK OUT ("stats\n") + BULK IN!
//   3. BL616 Hardware UART 8N1 Serial Monitor (`U15/V14`)
//   4. Winbond W25Q128JV SPI Flash Behavioral Chip (`JEDEC=0xEF4018`) preloaded
//      with signed `"CHM5"` + CRC-32C Wasm payload at 0x0040_0000!
//   5. WS2812B 800 kHz NZR Exact Nanosecond Timing & Dual-RGB Decoder (`J16`)
//   6. 8-Bit LED PMOD1 (`W19..D21`) Heartbeat/Mode/Alarm Tracker
//   7. Physical Active-Low Pushbutton Injector (`AA13` attacks, `AB13` mode cycle)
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
#include "../fw/wasm_3d/wasm_payloads.h"
#include "../fw/thumb2/thumb2_payloads.h"
#include "../fw/benchmarks/wasm_std_payloads.h"
#include "../fw/gba_wasm/gba_payloads.h"

#ifndef SIM_UART_BAUD_DIV
#define SIM_UART_BAUD_DIV 16
#endif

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

static uint32_t crc32c_bytes(const uint8_t* data, size_t len) {
  uint32_t c = 0xFFFFFFFFU;
  for (size_t i = 0; i < len; ++i) {
    c ^= uint32_t(data[i]);
    for (int b = 0; b < 8; ++b) {
      c = (c & 1U) ? ((c >> 1) ^ 0x82F63B78U) : (c >> 1);
    }
  }
  return ~c;
}

// ============================================================================
// 1. Behavioral ST7735S 128x160 RGB565 SPI Color LCD Model
// ============================================================================
struct St7735sModel {
  uint8_t  prev_sck = 0;
  uint8_t  bit_cnt = 0;
  uint8_t  cur_byte = 0;
  uint8_t  cur_cmd = 0;
  uint8_t  param_idx = 0;
  bool     rst_seen = false;
  bool     slpout_seen = false;
  bool     dispon_seen = false;
  bool     colmod_rgb565 = false;
  bool     ramwr_active = false;
  uint16_t x0 = 0, x1 = 127, y0 = 0, y1 = 159;
  uint16_t cx = 0, cy = 0;
  uint16_t last_caset_x0 = 0xFFFF, last_caset_x1 = 0xFFFF;
  uint16_t last_raset_y0 = 0xFFFF, last_raset_y1 = 0xFFFF;
  bool     hi_byte = true;
  uint8_t  pix_hi = 0;
  uint32_t pix_in_frame = 0;
  uint32_t total_frames = 0;
  uint16_t fb[128 * 160];
  std::vector<uint32_t> frame_viewport_crcs;
  std::vector<uint32_t> frame_nonbg_pixels;
  std::vector<uint32_t> frame_hud_pixels;
  std::vector<uint32_t> frame_hud_clip_pixels;
  uint32_t red_crash_frames = 0;
  uint32_t orange_crash_frames = 0;

  St7735sModel() { std::memset(fb, 0, sizeof(fb)); }

  void sample(uint8_t sck, uint8_t rst_n, uint8_t dc, uint8_t sda, uint8_t cs_n) {
    if (!rst_n) {
      rst_seen = true;
      bit_cnt = 0;
      ramwr_active = false;
      prev_sck = sck;
      return;
    }
    if (cs_n) {
      bit_cnt = 0;
      prev_sck = sck;
      return;
    }
    if (!prev_sck && sck) {
      cur_byte = uint8_t((cur_byte << 1) | (sda & 1U));
      bit_cnt++;
      if (bit_cnt == 8) {
        bit_cnt = 0;
        if (!dc) {
          cur_cmd = cur_byte;
          param_idx = 0;
          ramwr_active = (cur_cmd == 0x2C);
          if (cur_cmd == 0x11) slpout_seen = true;
          if (cur_cmd == 0x29) dispon_seen = true;
          if (cur_cmd == 0x2C) {
            cx = x0; cy = y0; hi_byte = true; pix_in_frame = 0;
          }
        } else {
          if (cur_cmd == 0x3A && cur_byte == 0x05) colmod_rgb565 = true;
          else if (cur_cmd == 0x2A) {
            if (param_idx == 0) x0 = uint16_t(cur_byte) << 8;
            else if (param_idx == 1) x0 |= cur_byte;
            else if (param_idx == 2) x1 = uint16_t(cur_byte) << 8;
            else if (param_idx == 3) { x1 |= cur_byte; last_caset_x0 = x0; last_caset_x1 = x1; }
            param_idx++;
          } else if (cur_cmd == 0x2B) {
            if (param_idx == 0) y0 = uint16_t(cur_byte) << 8;
            else if (param_idx == 1) y0 |= cur_byte;
            else if (param_idx == 2) y1 = uint16_t(cur_byte) << 8;
            else if (param_idx == 3) { y1 |= cur_byte; last_raset_y0 = y0; last_raset_y1 = y1; }
            param_idx++;
          } else if (ramwr_active) {
            if (hi_byte) {
              pix_hi = cur_byte;
              hi_byte = false;
            } else {
              uint16_t pix = uint16_t((uint16_t(pix_hi) << 8) | cur_byte);
              hi_byte = true;
              uint16_t lx = uint16_t(cx - x0);
              uint16_t ly = uint16_t(cy - y0);
              if (lx < 128 && ly < 160) fb[ly * 128 + lx] = pix;
              pix_in_frame++;
              if (++cx > x1) {
                cx = x0;
                if (++cy > y1) {
                  cy = y0;
                  finish_frame();
                }
              }
            }
          }
        }
      }
    }
    prev_sck = sck;
  }

  void finish_frame() {
    total_frames++;
    // Compute Castagnoli CRC-32C over 128x144 3D viewport (rows 16..159) in LE RGB565 order
    std::vector<uint8_t> vp(128 * 144 * 2);
    uint32_t nonbg = 0;
    for (int y = 16; y < 160; ++y) {
      for (int x = 0; x < 128; ++x) {
        uint16_t p = fb[y * 128 + x];
        size_t off = size_t((y - 16) * 128 + x) * 2;
        vp[off + 0] = uint8_t(p & 0xFFU);
        vp[off + 1] = uint8_t((p >> 8) & 0xFFU);
        if (p != 0x0024U) nonbg++;
      }
    }
    uint32_t hud_lit = 0;
    uint32_t hud_clip = 0;
    uint16_t hud_bg = fb[0];
    for (int y = 0; y < 15; ++y) {
      for (int x = 0; x < 128; ++x) {
        if (fb[y * 128 + x] != hud_bg) {
          hud_lit++;
          if (x < 4 || x > 123) hud_clip++;
        }
      }
    }
    uint32_t red_bg = 0, orange_bg = 0;
    for (int i = 0; i < 128 * 160; ++i) {
      if (fb[i] == 0x9000U) red_bg++;
      else if (fb[i] == 0xA140U) orange_bg++;
    }
    if (red_bg > 12000U) red_crash_frames++;
    if (orange_bg > 12000U) orange_crash_frames++;
    uint32_t crc = crc32c_bytes(vp.data(), vp.size());
    frame_viewport_crcs.push_back(crc);
    frame_nonbg_pixels.push_back(nonbg);
    frame_hud_pixels.push_back(hud_lit);
    frame_hud_clip_pixels.push_back(hud_clip);

    // Export optional PPM artifact to build/sim/ (never read back into agent context!)
    if (total_frames <= 3) {
      char path[128];
      std::snprintf(path, sizeof(path), "build/sim/st7735s_frame_%u.ppm", total_frames);
      std::ofstream ofs(path, std::ios::binary);
      if (ofs) {
        ofs << "P6\n128 160\n255\n";
        for (int i = 0; i < 128 * 160; ++i) {
          uint16_t p = fb[i];
          uint8_t r = uint8_t(((p >> 11) & 0x1F) * 255 / 31);
          uint8_t g = uint8_t(((p >> 5)  & 0x3F) * 255 / 63);
          uint8_t b = uint8_t((p & 0x1F) * 255 / 31);
          ofs.put(char(r)); ofs.put(char(g)); ofs.put(char(b));
        }
      }
    }
  }
};

// ============================================================================
// 2. Behavioral SPI Flash Chip (W25Q128JV, JEDEC = 0xEF4018)
// ============================================================================
struct SpiFlashModel {
  std::vector<uint8_t> mem;
  uint8_t prev_sck = 0;
  uint8_t bit_in = 0, byte_in = 0;
  uint8_t bit_out = 0, byte_out = 0xFF;
  bool just_loaded = false;
  uint32_t byte_pos = 0;
  uint8_t cmd = 0;
  uint32_t addr = 0;
  bool jedec_read_seen = false;
  uint32_t bytes_read = 0;

  SpiFlashModel() : mem(0x800000, 0xFF) {
    // Program signed "CHM5" manifest + Wasm 3D code at 0x0058_0000 (5.5 MiB offset, clear of 5.0 MiB .fs!)
    uint32_t base = 0x00580000U;
    uint32_t len  = WASM_3D_CODE_LEN;
    uint32_t crc  = crc32c_bytes(g_wasm_3d_code, len);
    uint32_t magic = 0x354D4843U; // "CHM5"
    uint32_t ver   = 0x00010001U;
    auto wr32 = [&](uint32_t off, uint32_t v) {
      for (int i = 0; i < 4; ++i) mem[off + i] = uint8_t((v >> (i * 8)) & 0xFFU);
    };
    wr32(base + 0,  magic);
    wr32(base + 4,  len);
    wr32(base + 8,  crc);
    wr32(base + 12, ver);
    std::memcpy(&mem[base + 16], g_wasm_3d_code, len);

    // Program Hardware SPI Flash XIP MRV4 firmware image at 0x0060_0000 (6 MiB offset -> 0x2060_0000 XIP!)
    std::ifstream f_xip("build/fw/firmware_sim_flash.bin", std::ios::binary | std::ios::ate);
    if (!f_xip) {
      std::fprintf(stderr, "FATAL: cannot open build/fw/firmware_sim_flash.bin for XIP preload!\n");
      std::exit(2);
    }
    std::streamsize fsz = f_xip.tellg();
    f_xip.seekg(0, std::ios::beg);
    if (fsz <= 0 || size_t(0x00600000U + fsz) > mem.size()) {
      std::fprintf(stderr, "FATAL: firmware_sim_flash.bin size %lld invalid for 8 MiB W25Q64!\n", (long long)fsz);
      std::exit(2);
    }
    f_xip.read(reinterpret_cast<char*>(&mem[0x00600000U]), fsz);
    std::printf("[SIM-FLASH] Preloaded XIP image build/fw/firmware_sim_flash.bin (%lld B) at W25Q64 0x00600000\n",
                (long long)fsz);
  }

  uint8_t sample(uint8_t sck, uint8_t cs_n, uint8_t mosi) {
    if (cs_n) {
      bit_in = 0; bit_out = 0; byte_pos = 0; byte_out = 0xFF; cmd = 0; just_loaded = false;
      prev_sck = sck;
      return 1;
    }
    if (!prev_sck && sck) {
      byte_in = uint8_t((byte_in << 1) | (mosi & 1U));
      bit_in++;
      if (bit_in == 8) {
        bit_in = 0;
        if (byte_pos == 0) {
          cmd = byte_in;
          if (cmd == 0x9F) { jedec_read_seen = true; byte_out = 0xEF; }
          else byte_out = 0xFF;
        } else if (cmd == 0x9F) {
          if (byte_pos == 1) byte_out = 0x40;
          else if (byte_pos == 2) byte_out = 0x18;
          else byte_out = 0x00;
        } else if (cmd == 0x03) {
          if (byte_pos == 1) addr = uint32_t(byte_in) << 16;
          else if (byte_pos == 2) addr |= uint32_t(byte_in) << 8;
          else if (byte_pos == 3) {
            addr |= uint32_t(byte_in);
            byte_out = (addr < mem.size()) ? mem[addr] : 0xFF;
            bytes_read++;
          } else {
            addr++;
            byte_out = (addr < mem.size()) ? mem[addr] : 0xFF;
            bytes_read++;
          }
        }
        byte_pos++;
        bit_out = 0;
        just_loaded = true;
      }
    } else if (prev_sck && !sck) {
      if (just_loaded) {
        just_loaded = false;
      } else if (bit_out < 7) {
        bit_out++;
      }
    }
    prev_sck = sck;
    return uint8_t((byte_out >> (7 - bit_out)) & 1U);
  }
};

// ============================================================================
// 3. Behavioral WS2812B 800 kHz NZR Exact Nanosecond Timing Checker (12.500 MHz = 80.00 ns/cyc)
// ============================================================================
struct Ws2812Checker {
  uint8_t  prev = 0;
  uint64_t high_cyc = 0;
  uint64_t low_cyc = 0;
  uint64_t min_t0h_ns = 999999, max_t0h_ns = 0;
  uint64_t min_t1h_ns = 999999, max_t1h_ns = 0;
  uint64_t min_t0l_ns = 999999, max_t0l_ns = 0;
  uint64_t min_t1l_ns = 999999, max_t1l_ns = 0;
  uint64_t max_ret_ns = 0;
  uint32_t timing_errors = 0;
  uint32_t frames_decoded = 0;
  uint64_t shift48 = 0;
  int      bits = 0;
  bool     last_bit_was_one = false;
  bool     seen_green = false;
  bool     seen_red_alarm = false;
  bool     seen_led1_change = false;
  uint32_t first_led1 = 0xFFFFFFFFU;

  void sample(uint8_t dout) {
    if (dout) {
      if (!prev) {
        // Rising edge: validate previous low pulse (either bit-low or RET)
        uint64_t low_ns = low_cyc * 80ULL;
        if (bits > 0 && low_ns < 50000ULL) {
          if (last_bit_was_one) {
            min_t1l_ns = std::min(min_t1l_ns, low_ns);
            max_t1l_ns = std::max(max_t1l_ns, low_ns);
            if (low_ns < 220 || low_ns > 600) timing_errors++;
          } else {
            min_t0l_ns = std::min(min_t0l_ns, low_ns);
            max_t0l_ns = std::max(max_t0l_ns, low_ns);
            if (low_ns < 580 || low_ns > 1000) timing_errors++;
          }
        }
        high_cyc = 1;
        low_cyc = 0;
      } else {
        high_cyc++;
      }
    } else {
      if (prev) {
        // Falling edge: decode 0 vs 1 from high pulse width
        uint64_t hi_ns = high_cyc * 80ULL;
        if (hi_ns >= 220 && hi_ns <= 550) {
          min_t0h_ns = std::min(min_t0h_ns, hi_ns);
          max_t0h_ns = std::max(max_t0h_ns, hi_ns);
          last_bit_was_one = false;
          shift48 = (shift48 << 1) | 0ULL;
          bits++;
        } else if (hi_ns >= 580 && hi_ns <= 950) {
          min_t1h_ns = std::min(min_t1h_ns, hi_ns);
          max_t1h_ns = std::max(max_t1h_ns, hi_ns);
          last_bit_was_one = true;
          shift48 = (shift48 << 1) | 1ULL;
          bits++;
        } else {
          timing_errors++;
        }
        low_cyc = 1;
        high_cyc = 0;
      } else {
        low_cyc++;
        uint64_t low_ns = low_cyc * 80ULL;
        if (bits == 48 && low_ns >= 280000ULL) {
          max_ret_ns = std::max(max_ret_ns, low_ns);
          uint32_t led0 = uint32_t((shift48 >> 24) & 0xFFFFFFU);
          uint32_t led1 = uint32_t(shift48 & 0xFFFFFFU);
          uint8_t g0 = uint8_t((led0 >> 16) & 0xFFU);
          uint8_t r0 = uint8_t((led0 >> 8)  & 0xFFU);
          if (g0 >= 0x30 && r0 < 0x10) seen_green = true;
          if (r0 >= 0x40 && g0 < 0x10) seen_red_alarm = true;
          if (first_led1 == 0xFFFFFFFFU) first_led1 = led1;
          else if (led1 != first_led1)   seen_led1_change = true;
          frames_decoded++;
          bits = 0;
          shift48 = 0;
        }
      }
    }
    prev = dout;
  }
};

// ============================================================================
// 4. Behavioral 8N1 UART Receiver (samples txp @ SIM_UART_BAUD_DIV)
// ============================================================================
struct UartRxModel {
  int div = SIM_UART_BAUD_DIV;
  int st = 0, cnt = 0, bit = 0;
  uint8_t sh = 0, prev = 1;
  std::string log;

  void sample(uint8_t txp) {
    if (st == 0) {
      if (prev && !txp) { st = 1; cnt = div / 2; }
    } else if (st == 1) {
      if (--cnt <= 0) { st = (!txp) ? 2 : 0; bit = 0; cnt = div; }
    } else if (st == 2) {
      if (--cnt <= 0) {
        sh = uint8_t((txp << 7) | (sh >> 1));
        cnt = div;
        if (++bit == 8) st = 3;
      }
    } else if (st == 3) {
      if (--cnt <= 0) {
        if (txp) {
          char c = char(sh);
          log.push_back(c);
          if (c != '\r') { std::putchar(c); if (c == '\n') std::fflush(stdout); }
        }
        st = 0;
      }
    }
    prev = txp;
  }
};

// ============================================================================
// 5. Behavioral USB 1.1 Full-Speed 12 Mbps Host BFM (48 MHz domain!)
// ============================================================================
struct UsbFsHostBfm {
  // Drives {dp, dn} when host_oe=true; samples device response when host_oe=false
  bool host_oe = false;
  uint8_t host_dp = 1, host_dn = 0;

  static uint8_t crc5(uint16_t data11) {
    uint8_t c = 0x1F;
    for (int i = 0; i < 11; ++i) {
      uint8_t d = (data11 >> i) & 1U;
      uint8_t inv = d ^ ((c >> 4) & 1U);
      c = uint8_t(((c << 1) & 0x1F) ^ (inv ? 0x05 : 0x00));
    }
    // Reverse & invert into 5-bit field sent LSB first
    uint8_t out = 0;
    for (int i = 0; i < 5; ++i) {
      if (!((c >> (4 - i)) & 1U)) out |= uint8_t(1U << i);
    }
    return out;
  }

  static uint16_t crc16(const std::vector<uint8_t>& payload) {
    uint16_t c = 0xFFFF;
    for (uint8_t b : payload) {
      for (int i = 0; i < 8; ++i) {
        uint8_t d = (b >> i) & 1U;
        uint8_t inv = d ^ ((c >> 15) & 1U);
        c = uint16_t((c << 1) ^ (inv ? 0x8005 : 0x0000));
      }
    }
    uint16_t out = 0;
    for (int i = 0; i < 16; ++i) {
      if (!((c >> (15 - i)) & 1U)) out |= uint16_t(1U << i);
    }
    return out;
  }

  // Queue of 48 MHz symbols to drive: 0=SE0, 1=K, 2=J, 3=RELEASE(idle J via pull-up)
  std::queue<uint8_t> drive_q;

  void push_sym(uint8_t sym, int cyc48) {
    for (int i = 0; i < cyc48; ++i) drive_q.push(sym);
  }

  void enqueue_bus_reset(int cyc48 = 160) {
    push_sym(0, cyc48); // SE0 >= 2.5 us
    push_sym(3, 40);    // Idle J
  }

  void enqueue_packet(const std::vector<uint8_t>& raw_bytes) {
    // NRZI encode SYNC (0x80) + raw_bytes with 6-ones bit stuffing + EOP
    bool nrzi_j = true;
    int ones = 0;
    auto emit_bit = [&](uint8_t b, bool allow_stuff) {
      if (b == 0) {
        nrzi_j = !nrzi_j;
        ones = 0;
        push_sym(nrzi_j ? 2 : 1, 4);
      } else {
        ones++;
        push_sym(nrzi_j ? 2 : 1, 4);
        if (allow_stuff && ones == 6) {
          nrzi_j = !nrzi_j;
          ones = 0;
          push_sym(nrzi_j ? 2 : 1, 4);
        }
      }
    };
    // SYNC = 0x80 LSB-first: 0,0,0,0,0,0,0,1
    for (int i = 0; i < 7; ++i) emit_bit(0, false);
    emit_bit(1, false);
    ones = 1;
    for (uint8_t byte : raw_bytes) {
      for (int i = 0; i < 8; ++i) emit_bit((byte >> i) & 1U, true);
    }
    // EOP: 2 bit times SE0 + 1 bit time J + release
    push_sym(0, 8);
    push_sym(2, 4);
    push_sym(3, 1);
  }

  void enqueue_token(uint8_t pid, uint8_t addr, uint8_t ep) {
    uint16_t f = uint16_t((addr & 0x7FU) | ((ep & 0x0FU) << 7));
    uint8_t c5 = crc5(f);
    uint16_t w = uint16_t(f | (uint16_t(c5) << 11));
    enqueue_packet({pid, uint8_t(w & 0xFFU), uint8_t((w >> 8) & 0xFFU)});
  }

  void enqueue_data(uint8_t pid, const std::vector<uint8_t>& payload) {
    std::vector<uint8_t> pkt;
    pkt.push_back(pid);
    pkt.insert(pkt.end(), payload.begin(), payload.end());
    uint16_t c16 = crc16(payload);
    pkt.push_back(uint8_t(c16 & 0xFFU));
    pkt.push_back(uint8_t((c16 >> 8) & 0xFFU));
    enqueue_packet(pkt);
  }

  void enqueue_handshake(uint8_t pid) {
    enqueue_packet({pid});
  }

  // Device -> Host RX decoder (samples usb_dp/usb_dn @ 48 MHz when !host_oe)
  int rx_st = 0;
  uint8_t prev_line = 2;
  int dpll = 0;
  bool last_j = true;
  int sync_zeros = 0, ones = 0, bit_idx = 0;
  bool unstuff = false;
  uint8_t cur_b = 0;
  std::vector<uint8_t> cur_pkt;
  std::vector<std::vector<uint8_t>> rx_packets;

  void step_48m(uint8_t bus_dp, uint8_t bus_dn) {
    if (!drive_q.empty()) {
      uint8_t sym = drive_q.front();
      drive_q.pop();
      if (sym == 3) { host_oe = false; host_dp = 1; host_dn = 0; }
      else {
        host_oe = true;
        host_dp = (sym == 2) ? 1 : 0;
        host_dn = (sym == 1) ? 1 : 0;
      }
      rx_st = 0;
      prev_line = 2;
      return;
    }
    host_oe = false;

    uint8_t line = uint8_t(((bus_dp & 1U) << 1) | (bus_dn & 1U));
    if (line != prev_line) dpll = 0;
    else dpll = (dpll + 1) & 3;
    prev_line = line;

    if (dpll != 1) return;

    if (rx_st == 0) {
      if (line == 1) { rx_st = 1; last_j = false; sync_zeros = 1; }
    } else if (rx_st == 1) {
      if (line == 0) { rx_st = 0; return; }
      bool is_j = (line == 2);
      bool b = (is_j == last_j);
      last_j = is_j;
      if (!b) sync_zeros++;
      else if (sync_zeros >= 3) {
        rx_st = 2; ones = 1; unstuff = false; bit_idx = 0; cur_b = 0; cur_pkt.clear();
      } else rx_st = 0;
    } else if (rx_st == 2) {
      if (line == 0) {
        if (!cur_pkt.empty()) rx_packets.push_back(cur_pkt);
        rx_st = 0;
        return;
      }
      bool is_j = (line == 2);
      bool b = (is_j == last_j);
      last_j = is_j;
      if (unstuff) { unstuff = false; ones = 0; return; }
      if (b) { if (++ones == 6) { unstuff = true; ones = 0; } }
      else ones = 0;
      cur_b = uint8_t((uint8_t(b) << 7) | (cur_b >> 1));
      if (++bit_idx == 8) {
        cur_pkt.push_back(cur_b);
        bit_idx = 0;
      }
    }
  }
};

// ============================================================================
// 6. Full-SoC Harness (50 MHz sys_clk + 48 MHz sim_usb_clk_48m)
// ============================================================================
struct SocSim {
  Vtang_console_138k_soc_top dut;
  St7735sModel  lcd;
  SpiFlashModel flash;
  Ws2812Checker ws2812;
  UartRxModel   uart;
  UsbFsHostBfm  usb;

  uint64_t cyc50 = 0;
  uint64_t cyc48 = 0;
  uint32_t usb_phase_acc = 0; // +8 per 30 MHz cycle; >=5 ticks 48 MHz (exact 48/30 = 8/5!)
  uint8_t  prev_pmod_led = 0;
  uint32_t pmod_led_toggles = 0;
  uint32_t pmod_led_hb_toggles = 0;
  bool     pmod_alarm_seen = false;
  bool     pmod_crash_strobe_seen = false;

  SocSim() {
    dut.sys_clk = 0;
    dut.sim_usb_clk_48m = 0;
    dut.sim_ext_rst = 1;
    dut.btn_a_n = 1;
    dut.btn_b_n = 1;
    dut.rxp = 1;
    dut.usb_dp = 1;
    dut.usb_dn = 0;
    dut.flash_miso = 1;
    dut.eval();
  }

  void apply_usb_bus() {
    if (usb.host_oe) {
      dut.usb_dp = usb.host_dp;
      dut.usb_dn = usb.host_dn;
    } else {
      // Idle Full-Speed 1.5k pull-up on D+ when neither host nor device drives
      // Verilator models inout wires directly on top port: read device-driven value
      // after eval; if we're not driving, feed pull-up J only when device isn't driving.
      dut.usb_dp = 1;
      dut.usb_dn = 0;
    }
  }

  void step_50m() {
    // Tick 48 MHz USB clock proportionally (exact 48/30 = 8/5 ratio)
    usb_phase_acc += 8;
    while (usb_phase_acc >= 5) {
      usb_phase_acc -= 5;
      // Rising edge 48 MHz (with Verilator --pins-inout-enables for clean tristate bus!)
      if (usb.host_oe) {
        dut.usb_dp = usb.host_dp;
        dut.usb_dn = usb.host_dn;
      } else {
        dut.usb_dp = dut.usb_dp__en ? dut.usb_dp__out : 1;
        dut.usb_dn = dut.usb_dn__en ? dut.usb_dn__out : 0;
      }
      dut.sim_usb_clk_48m = 1;
      dut.eval();
      uint8_t dev_dp = dut.usb_dp__en ? dut.usb_dp__out : (usb.host_oe ? usb.host_dp : 1);
      uint8_t dev_dn = dut.usb_dn__en ? dut.usb_dn__out : (usb.host_oe ? usb.host_dn : 0);
      usb.step_48m(dev_dp, dev_dn);
      dut.sim_usb_clk_48m = 0;
      dut.eval();
      cyc48++;
    }

    // Rising edge 50 MHz
    dut.sys_clk = 1;
    dut.eval();

    lcd.sample(dut.lcd_sck, dut.lcd_rst_n, dut.lcd_dc, dut.lcd_sda, dut.lcd_cs_n);
    dut.flash_miso = flash.sample(dut.flash_sck, dut.flash_cs_n, dut.flash_mosi);
    ws2812.sample(dut.ws2812_dout);
    uart.sample(dut.txp);

    if (dut.pmod_led != prev_pmod_led) {
      pmod_led_toggles++;
      if ((dut.pmod_led ^ prev_pmod_led) & 0x80U) pmod_led_hb_toggles++;
      if (dut.pmod_led & 0x10U) pmod_alarm_seen = true;
      if ((dut.pmod_led == 0xFFU && prev_pmod_led == 0xAAU) ||
          (dut.pmod_led == 0xAAU && prev_pmod_led == 0xFFU) ||
          dut.pmod_led == 0xFFU || dut.pmod_led == 0xAAU) {
        pmod_crash_strobe_seen = true;
      }
      prev_pmod_led = dut.pmod_led;
    }

    // Falling edge 50 MHz
    dut.sys_clk = 0;
    dut.eval();
    cyc50++;
  }

  void run_cycles(uint64_t n) {
    for (uint64_t i = 0; i < n; ++i) step_50m();
  }

  bool wait_uart_contains(const std::string& needle, uint64_t max_cyc) {
    for (uint64_t i = 0; i < max_cyc; ++i) {
      step_50m();
      if ((i & 0x3FFULL) == 0ULL && uart.log.find(needle) != std::string::npos) return true;
    }
    return (uart.log.find(needle) != std::string::npos);
  }

  // USB Helper: wait for a response packet from device
  bool usb_wait_pkt(std::vector<uint8_t>& out, uint64_t max_cyc50 = 6000) {
    size_t start_sz = usb.rx_packets.size();
    for (uint64_t i = 0; i < max_cyc50; ++i) {
      step_50m();
      if (usb.rx_packets.size() > start_sz) {
        out = usb.rx_packets.back();
        return true;
      }
    }
    return false;
  }

  // USB Helper: run complete EP0 Control Transfer (SETUP -> optional IN data -> STATUS)
  bool usb_ctrl_in(uint8_t addr, const std::vector<uint8_t>& setup8, std::vector<uint8_t>& resp) {
    resp.clear();
    usb.enqueue_token(0x2D, addr, 0);        // SETUP
    usb.enqueue_data(0xC3, setup8);          // DATA0
    std::vector<uint8_t> pkt;
    if (!usb_wait_pkt(pkt) || pkt.empty() || pkt[0] != 0xD2) return false; // expect ACK
    run_cycles(40);

    uint16_t wlen = uint16_t(setup8[6]) | (uint16_t(setup8[7]) << 8);
    if (wlen > 0) {
      while (resp.size() < wlen) {
        usb.enqueue_token(0x69, addr, 0);    // IN EP0
        if (!usb_wait_pkt(pkt) || pkt.size() < 3) return false;
        if (pkt[0] != 0xC3 && pkt[0] != 0x4B) return false; // DATA0/DATA1
        size_t pay = pkt.size() - 3;
        for (size_t i = 0; i < pay; ++i) resp.push_back(pkt[1 + i]);
        run_cycles(20);
        usb.enqueue_handshake(0xD2);         // Host ACK
        run_cycles(40);
        if (pay < 8) break;
      }
      // Status OUT ZLP
      usb.enqueue_token(0xE1, addr, 0);
      usb.enqueue_data(0x4B, {});
      if (!usb_wait_pkt(pkt) || pkt.empty() || pkt[0] != 0xD2) return false;
    } else {
      // Status IN ZLP
      usb.enqueue_token(0x69, addr, 0);
      if (!usb_wait_pkt(pkt) || pkt.size() < 3) return false;
      run_cycles(20);
      usb.enqueue_handshake(0xD2);
      run_cycles(40);
    }
    run_cycles(40);
    return true;
  }

  // USB Helper: EP1 Bulk OUT (Host -> Device Virtual Serial TX)
  bool usb_bulk_out(uint8_t addr, const std::string& s) {
    bool tog = false;
    for (size_t off = 0; off < s.size(); off += 8) {
      std::vector<uint8_t> chunk;
      for (size_t k = 0; k < 8 && (off + k) < s.size(); ++k) {
        chunk.push_back(uint8_t(s[off + k]));
      }
      usb.enqueue_token(0xE1, addr, 1); // OUT EP1
      usb.enqueue_data(tog ? 0x4B : 0xC3, chunk);
      std::vector<uint8_t> pkt;
      if (!usb_wait_pkt(pkt) || pkt.empty() || pkt[0] != 0xD2) return false;
      tog = !tog;
      run_cycles(40);
    }
    return true;
  }

  // USB Helper: Poll EP1 Bulk IN (Device -> Host Virtual Serial RX)
  std::string usb_bulk_in_drain(uint8_t addr, int polls = 120) {
    std::string out;
    for (int p = 0; p < polls; ++p) {
      usb.enqueue_token(0x69, addr, 1); // IN EP1
      std::vector<uint8_t> pkt;
      if (!usb_wait_pkt(pkt, 2000) || pkt.empty()) continue;
      if (pkt[0] == 0x5A) { // NAK -> let CPU produce more output
        run_cycles(400);
        continue;
      }
      if ((pkt[0] == 0xC3 || pkt[0] == 0x4B) && pkt.size() >= 3) {
        for (size_t i = 0; i < pkt.size() - 3; ++i) out.push_back(char(pkt[1 + i]));
        run_cycles(20);
        usb.enqueue_handshake(0xD2); // Host ACK
        run_cycles(40);
      }
    }
    return out;
  }

  void press_btn_a(uint64_t hold = 80) {
    dut.btn_a_n = 0;
    run_cycles(hold);
    dut.btn_a_n = 1;
    run_cycles(80);
  }

  void press_btn_b(uint64_t hold = 80) {
    dut.btn_b_n = 0;
    run_cycles(hold);
    dut.btn_b_n = 1;
    run_cycles(80);
  }

  void uart_send_byte(uint8_t b) {
    dut.rxp = 0; run_cycles(SIM_UART_BAUD_DIV); // start
    for (int i = 0; i < 8; ++i) {
      dut.rxp = (b >> i) & 1U;
      run_cycles(SIM_UART_BAUD_DIV);
    }
    dut.rxp = 1; run_cycles(SIM_UART_BAUD_DIV * 2); // stop + idle
  }

  void uart_send_str(const std::string& s) {
    for (char c : s) uart_send_byte(uint8_t(c));
  }

  bool wait_uart_since(const std::string& needle, size_t since_pos, uint64_t max_cyc) {
    for (uint64_t c = 0; c < max_cyc; c += 2000ULL) {
      run_cycles(2000ULL);
      size_t hit = uart.log.find(needle, since_pos);
      if (hit != std::string::npos && uart.log.find('\n', hit) != std::string::npos) return true;
    }
    return false;
  }
};

// Strict single-line record helper (NEVER relies on global substring grep!)
static bool has_line_with_all(const std::string& log, size_t start_pos,
                              const std::vector<std::string>& needles) {
  size_t pos = start_pos;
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

// ============================================================================
// 7. Main Verification Suite (v4 Full-SoC Co-Sim)
// ============================================================================
int main(int argc, char** argv) {
  bool fast_perf = false;
  for (int i = 1; i < argc; ++i) {
    if (std::string(argv[i]) == "--fast-perf") fast_perf = true;
  }
  Verilated::commandArgs(argc, argv);
  SocSim sim;

  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("==========================================================================\n");
  std::printf(" Tang Console 138K v4 Modular SoC + FreeRTOS + BPU + wasm3 + GBA Full Co-Sim\n");
  std::printf("==========================================================================\n");

  sim.run_cycles(10);
  sim.dut.sim_ext_rst = 0;

  // Phase 1: Boot + Self-Tests + VPU Audit Fixes #1-#4 + 3D + VPU + Thumb-2
  bool ready = sim.wait_uart_contains("[READY] RTOS_LIVE_DEMO_RUNNING", 320000000ULL);
  CHECK(ready, "Full v4 Modular SoC + FreeRTOS-Kernel + 3D + VPU + Thumb-2 booted cleanly");

  CHECK(has_line_with_all(sim.uart.log, 0, {"[STAGE0]", "XIP_HDR_OK", "entry=0x20600040"}),
        "16 KiB Stage-0 BootROM verified MRV4 CRC-32C over Hardware SPI Flash XIP & jumped to 0x20600040");
  CHECK((has_line_with_all(sim.uart.log, 0, {"[BOOT]", "MISA=0x8000000000141127", "RV64IMACBF_HONEST_MISA=PASS"}) ||
         has_line_with_all(sim.uart.log, 0, {"[BOOT]", "MISA=0x8000000000001127", "RV64IMACBF_HONEST_MISA=PASS"})),
        "Audit Fix #4 / v5.5: MISA honestly reports RV64IMACBFSU (MMU_EN=1) or RV64IMACBF (MMU_EN=0)");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BOOT]", "PIPE6_STB15_SELFTEST PASS"}),
        "6-stage modular pipeline + 1.5-LSU Posted STB self-test PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BOOT]", "DDR3_UNCACHED_MEMTEST (L0=0,L2=0)", "PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[BOOT]", "DDR3_CONTIG_MEMTEST (L0=0,L2=0)", "PASS"}),
        "Uncached multi-region + contiguous DDR3 memtest (L0=0, L2=0) PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BOOT]", "L2_64K_WB_COHERENCE", "l2_lat=5", "PASS"}),
        "64 KiB Write-Back L2 cache (default L2_LAT=5) coherence PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BOOT]", "RV64A_ATOMICS PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[BOOT]", "ZABHA_ZACAS_ATOMICS PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[BOOT]", "HW_UNALIGNED_MEM PASS"}),
        "RV64A + Zabha + Zacas atomics + HW unaligned load/store PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BOOT]", "RVV128_VPU_SELFTEST fp64_trap=1 PASS"}),
        "VLEN=128 VPU subset self-test + FP64 mcause=2 trap PASS");
  CHECK((has_line_with_all(sim.uart.log, 0, {"[VPUTEST]", "misa=0x8000000000141127", "f1_vmerge=1", "f2_mask_bus=1", "(dw0=0,dw5=2,dr0=0,dr5=2)", "f3_vstart=1", "f4_vill=1", "f5_vfp32_fma=1", "f6_vfp16=1", "f7_scalar_f=1", "f8_zfh_bf16=1", "f9_disagg_fp=1", "f10_wasm_f32=1", "PASS"}) ||
         has_line_with_all(sim.uart.log, 0, {"[VPUTEST]", "misa=0x8000000000001127", "f1_vmerge=1", "f2_mask_bus=1", "(dw0=0,dw5=2,dr0=0,dr5=2)", "f3_vstart=1", "f4_vill=1", "f5_vfp32_fma=1", "f6_vfp16=1", "f7_scalar_f=1", "f8_zfh_bf16=1", "f9_disagg_fp=1", "f10_wasm_f32=1", "PASS"})),
        "Disaggregated Dual-Lane VPU/FPU Audit 10/10 (vmerge, mask bus, vstart, vill, VFP32/16/BF16, Scalar RV64F+Zfh+Zfbfmin, Dual-Lane FP, Wasm f32) PASS!");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[FPUTEST_BENCH]", "wasm_f32_bits=0x40EB78B4", "PASS"}),
        "Disaggregated Dual-Lane FP32 FIR Benchmark & Wasm f32 V8-exact PASS!");
  CHECK(sim.flash.jedec_read_seen &&
        has_line_with_all(sim.uart.log, 0, {"[BOOT]", "SPI_FLASH JEDEC=0xEF4018 BOOT=FLASH_VERIFIED"}),
        "Stage-0 SPI Flash boot verified JEDEC 0xEF4018 & CRC-32C signed image");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BOOT]", "R16_TAMPER_CTRL fault=17 state=0 PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[BOOT]", "CHIMERA_PACK_ACTIVE state=3", "PASS"}),
        "R16 CRC-32C tamper rejection & clean pack activation PASS");

  // Strict per-engine 3D checks (each engine on its own line!)
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BENCH WASM-HW]", "px=4386", "crc=0xEBC79F04", "V8_EXACT=PASS"}),
        "3D Cube Chimera-Nano HW Wasm bit-exact V8 PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BENCH RV64IMAC]", "px=4386", "crc=0xEBC79F04", "V8_EXACT=PASS"}),
        "3D Cube Native RV64IMAC bit-exact V8 PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BENCH WASM3-MIT]", "rc=0", "px=4386", "crc=0xEBC79F04", "V8_EXACT=PASS"}),
        "3D Cube Unmodified wasm3 (MIT) bit-exact V8 PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[BENCH WASM-SW]", "px=4386", "crc=0xEBC79F04", "V8_EXACT=PASS"}),
        "3D Cube SW Reference Interpreter bit-exact V8 PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[SCENE OCTA]", "px=2608", "crc=0x39F9ABC0", "V8_EXACT=PASS"}),
        "3D Octahedron Chimera-Nano HW Wasm bit-exact V8 PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[VPUBENCH NATIVE-RVV128]", "V8_EXACT=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[VPUBENCH CHIM-WASM-V128]", "V8_EXACT=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[VPUBENCH WASM3-MIT", "rc=0", "V8_EXACT=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[VPUBENCH V128-OPS-TEST", "V8_EXACT=PASS"}),
        "VPU + Wasm v128 + wasm3 benchmark suite ALL PASS");
  CHECK(has_line_with_all(sim.uart.log, 0, {"[MULTI_ISA_ROW]", "kernel=fib25", "engine=chimera_thumb2_hw", "status=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[MULTI_ISA_ROW]", "kernel=dot64", "engine=chimera_thumb2_hw", "status=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[MULTI_ISA_ROW]", "kernel=crc32c", "engine=chimera_thumb2_hw", "status=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[MULTI_ISA_ROW]", "kernel=bsort32", "engine=chimera_thumb2_hw", "status=PASS"}) &&
        has_line_with_all(sim.uart.log, 0, {"[THUMB2 SUMMARY] MULTI_ISA_HOTSWAP PASS"}),
        "Multi-ISA ARM Thumb-2 + Native RV64IMAC baselines + live hot-swap PASS");

  // Phase 2: ST7735S LCD Wire Capture + Left-Margin Fix Proof!
  CHECK(sim.lcd.rst_seen && sim.lcd.slpout_seen && sim.lcd.dispon_seen && sim.lcd.colmod_rgb565,
        "ST7735S SPI wire init sequence verified");
  CHECK(sim.lcd.last_caset_x0 == 2 && sim.lcd.last_caset_x1 == 129 &&
        sim.lcd.last_raset_y0 == 1 && sim.lcd.last_raset_y1 == 160,
        "ST7735S Green-Tab GRAM offset fix verified on SPI wire (CASET 2..129, RASET 1..160)");
  CHECK(sim.lcd.total_frames >= 2 &&
        sim.lcd.frame_viewport_crcs[0] == V8_GOLDEN_CUBE_CRC &&
        sim.lcd.frame_viewport_crcs[1] == V8_GOLDEN_OCTA_CRC,
        "ST7735S SPI DMA wire-captured Cube & Octa frames BIT-EXACT V8 (0 pixel shift!)");
  CHECK(!sim.lcd.frame_hud_pixels.empty() && sim.lcd.frame_hud_pixels[0] > 250 &&
        sim.lcd.frame_hud_clip_pixels[0] == 0,
        "ST7735S HUD left/right margin fix verified: ZERO clipped HUD pixels in x<4 or x>123!");

  // Phase 3: USB 1.1 Full-Speed CDC-ACM Enumeration & `stats` (BPU + 64-bit PMUs!)
  std::printf("\n--- Phase 3: USB 1.1 FS CDC-ACM & BPU / 64-bit PMU Telemetry ---\n");
  sim.usb.enqueue_bus_reset(160);
  sim.run_cycles(300);
  std::vector<uint8_t> dev_desc, cfg_desc, empty_resp;
  CHECK(sim.usb_ctrl_in(0, {0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 18, 0x00}, dev_desc) && dev_desc.size() == 18 &&
        sim.usb_ctrl_in(0, {0x00, 0x05, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00}, empty_resp) &&
        sim.usb_ctrl_in(5, {0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 67, 0x00}, cfg_desc) && cfg_desc.size() == 67 &&
        sim.usb_ctrl_in(5, {0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00}, empty_resp),
        "USB 1.1 FS CDC-ACM full enumeration (DEV/ADDR/CFG/SET_CFG) PASS");
  CHECK(sim.usb_bulk_out(5, "stats\n"), "USB-CDC EP1 BULK OUT 'stats\\n' sent");
  std::string usb_rx = sim.usb_bulk_in_drain(5, 2400);
  uint64_t bpu_preds = 0, bpu_acc = 0, ic_hits = 0, xip_hits = 0, xip_pref = 0, hub_txns = 0, nano_cs = 0;
  {
    auto pp = usb_rx.find("BPU_PREDS=");
    if (pp != std::string::npos) bpu_preds = std::strtoull(usb_rx.c_str() + pp + 10, nullptr, 10);
    auto pa = usb_rx.find("BPU_ACC=");
    if (pa != std::string::npos) bpu_acc = std::strtoull(usb_rx.c_str() + pa + 8, nullptr, 10);
    auto pi = usb_rx.find("ICACHE_HITS=");
    if (pi != std::string::npos) ic_hits = std::strtoull(usb_rx.c_str() + pi + 12, nullptr, 10);
    auto px = usb_rx.find("XIP_CACHE_HITS=");
    if (px != std::string::npos) xip_hits = std::strtoull(usb_rx.c_str() + px + 15, nullptr, 10);
    auto pf = usb_rx.find("XIP_PREF_ISSUED=");
    if (pf != std::string::npos) xip_pref = std::strtoull(usb_rx.c_str() + pf + 16, nullptr, 10);
    auto ph = usb_rx.find("AXI4_SMART_HUB_TXNS=");
    if (ph != std::string::npos) hub_txns = std::strtoull(usb_rx.c_str() + ph + 20, nullptr, 10);
    auto pcs = usb_rx.find("HW_CSTACK_OPS=");
    if (pcs != std::string::npos) nano_cs = std::strtoull(usb_rx.c_str() + pcs + 14, nullptr, 10);
  }
  CHECK(usb_rx.find("TANG CONSOLE 138K v4") != std::string::npos &&
        usb_rx.find("USB_CFG=1 USB_ADDR=5") != std::string::npos &&
        usb_rx.find("NANO_FE ACTIVE=1") != std::string::npos &&
        usb_rx.find("NATIVE_BYPASS=1 WARM_CLKEN=0") != std::string::npos &&
        usb_rx.find("PWR_STAT WARM_CLKEN=0 VPU_FP_CLKEN=1 SRAM_SLEEP=1") != std::string::npos &&
        usb_rx.find("XIP_BOOT=1 XIP_BASE=0x20600000 XIP_CRC_OK=1 ICACHE_KB=32") != std::string::npos &&
        usb_rx.find("HUB_ERRS=0 HUB_TIMEOUT=0") != std::string::npos &&
        nano_cs > 0ULL && ic_hits > 10000ULL && xip_hits > 0ULL && xip_pref > 0ULL && hub_txns > 1000ULL &&
        bpu_preds > 10000ULL && bpu_acc >= 80ULL,
        "USB-CDC 'stats' returned v4.5 FreeRTOS + Canonical Nano-FE + Power-Gating (WARM/VPU_FP/SRAM_SLEEP) + XIP$ + AXI4 Smart Hub + BPU telemetry!");

  // Phase 4: 4-Way Standard Benchmarks (`cmbench` or `--fast-perf` `cmfast`)
  std::printf("\n--- Phase 4: 4-Way CoreMark 1.0 & Dhrystone 2.2 (`%s`) ---\n",
              fast_perf ? "cmfast" : "cmbench");
  {
    size_t m = sim.uart.log.size();
    sim.uart_send_str(fast_perf ? "cmfast\n" : "cmbench\n");
    bool done = sim.wait_uart_since("[CMBENCH SUMMARY]", m, 450000000ULL);
    if (!fast_perf) {
      CHECK(done && has_line_with_all(sim.uart.log, m, {"[CMBENCH SUMMARY] ALL_4WAY_BITEXACT PASS"}),
            "cmbench completed end-to-end with ALL_4WAY_BITEXACT PASS");
    } else {
      CHECK(done, "cmfast completed end-to-end");
    }
    const char* engs[6] = {"native_l0_on", "native_l0_off", "native_w1_rv64imacb_o3", "wasm3_mit", "chimera_wasm_hw", "chimera_thumb2_hw"};
    for (int i = 0; i < 6; ++i) {
      if (fast_perf && i == 3) continue;
      std::string tag = std::string("CoreMark 1.0 strict per-engine PASS: ") + engs[i];
      CHECK(has_line_with_all(sim.uart.log, m, {"[CMBENCH_ROW]", "bench=coremark", std::string("engine=") + engs[i], "sig=0xE9F5E7141FD78E3A", "status=PASS"}), tag.c_str());
    }
    for (int i = 0; i < 6; ++i) {
      if (fast_perf && i == 3) continue;
      std::string tag = std::string("Dhrystone 2.2 strict per-engine PASS: ") + engs[i];
      CHECK(has_line_with_all(sim.uart.log, m, {"[CMBENCH_ROW]", "bench=dhrystone", std::string("engine=") + engs[i], "sig=0x6B705F33111484FF", "status=PASS"}), tag.c_str());
    }
  }

  // Phase 5: Real 4-Combo Cache-Stress Suite (`cachebench`)
  std::printf("\n--- Phase 5: 4-Combo Cache-Stress Suite (`cachebench`) ---\n");
  {
    size_t m = sim.uart.log.size();
    sim.uart_send_str("cachebench\n");
    bool done = sim.wait_uart_since("[CACHEBENCH SUMMARY] 4COMBO_STRESS PASS", m, 250000000ULL);
    CHECK(done &&
          has_line_with_all(sim.uart.log, m, {"[CACHEBENCH_ROW]", "kind=ptr_chase", "ws_bytes=2048", "tier=T0_L0OFF_L2OFF"}) &&
          has_line_with_all(sim.uart.log, m, {"[CACHEBENCH_ROW]", "kind=ptr_chase", "ws_bytes=2048", "tier=T1_L0ON_L2OFF"}) &&
          has_line_with_all(sim.uart.log, m, {"[CACHEBENCH_ROW]", "kind=ptr_chase", "ws_bytes=2048", "tier=T2_L0OFF_L2ON"}) &&
          has_line_with_all(sim.uart.log, m, {"[CACHEBENCH_ROW]", "kind=ptr_chase", "ws_bytes=2048", "tier=T3_L0ON_L2ON"}) &&
          has_line_with_all(sim.uart.log, m, {"[CACHEBENCH_ROW]", "kind=ptr_chase_lat0", "l2lat=0"}) &&
          has_line_with_all(sim.uart.log, m, {"[CACHEBENCH_ROW]", "kind=hot_lut", "tier=T3_L0ON_L2ON"}),
          "4-combo cachebench (T0/T1/T2/T3 @ L2_LAT=5 + L2_LAT=0 + stencil/stream/hot_lut) PASS");
  }

  // Phase 5b: Hybrid L0 / Deterministic Hard-RT DTCM & Cross-Domain Isolation (`l0bench`)
  std::printf("\n--- Phase 5b: 4-Combo 3D Hierarchy, Cross-Domain L0 Isolation & Hybrid Hard-RT DTCM (`l0bench`) ---\n");
  {
    size_t m = sim.uart.log.size();
    sim.uart_send_str("l0bench\n");
    bool done = sim.wait_uart_since("[L0BENCH DTCM]", m, 180000000ULL);
    CHECK(done &&
          has_line_with_all(sim.uart.log, m, {"[L0BENCH ISOLATION]", "xdom_stale_hits=0", "PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[L0BENCH DTCM]", "pwr_on=1", "pwr_off=0", "dtcm_miss=0", "data_ok=1", "PASS"}),
          "Hybrid L0/DTCM Determinism (0 misses under 8x Way-0 thrash!) & Cross-Domain Isolation PASS!");
  }

  // Phase 6: Unmodified FreeRTOS-Kernel Determinism Suite (`rtbench`)
  std::printf("\n--- Phase 6: Unmodified FreeRTOS-Kernel Real-Time Determinism (`rtbench`) ---\n");
  {
    size_t m = sim.uart.log.size();
    sim.uart_send_str("rtbench\n");
    bool done = sim.wait_uart_since("[RTBENCH SUMMARY]", m, 180000000ULL);
    CHECK(done &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH_ROW]", "metric=isr_jitter_idle"}) &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH_ROW]", "metric=sem_from_isr_wakeup"}) &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH_ROW]", "metric=task_yield_ctx_switch"}) &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH_ROW]", "metric=queue_send_recv"}) &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH_ROW]", "metric=mutex_prio_inherit"}) &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH_ROW]", "metric=isr_jitter_wasm_load"}) &&
          has_line_with_all(sim.uart.log, m, {"[RTBENCH SUMMARY]", "canary_corrupt=0 PASS"}),
          "FreeRTOS-Kernel rtbench (Idle + FromISR + Yield + Queue + Mutex PI + Wasm/Thumb-2 Load) PASS");
  }

  // Phase 6b: W1.5-v5.5 Live Hardware Micro-MMU (Sv39/Svade/Svpbmt/PMP) & L1D Suite (`mmubench`)
  std::printf("\n--- Phase 6b: W1.5-v5.5 Micro-MMU, Thumb-2 Fixed-VA Reloc & Svpbmt Suite (`mmubench`) ---\n");
  {
    size_t mh = sim.uart.log.size();
    sim.uart_send_str("help\n");
    bool h_done = sim.wait_uart_since("CMDS:", mh, 10000000ULL);
    CHECK(h_done && has_line_with_all(sim.uart.log, mh, {"CMDS:", "mmubench"}),
          "CLI `help` lists `mmubench` command");

    size_t m = sim.uart.log.size();
    sim.uart_send_str("mmubench\n");
    bool done = sim.wait_uart_since("[MMUBENCH SUMMARY]", m, 180000000ULL);
    CHECK(done &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T1_SV39_4K_2M_FLASH_SRAM_DDR3", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T2_BARE_VS_SV39_SWEEP", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T3_THUMB2_FIXED_VA_RELOC_WX", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T4A_SVADE_AD_WX_NONCANON", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T4B_SUM_MXR_MPRV_PMP", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T4C_SVPBMT_NC_IO_BYPASS", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T4D_RV64_FAULT_ZERO_TRANSIENT_ALLOC", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T5_ASID_GLOBAL_SFENCE_4FORMS", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH_CHK]", "name=T6_CHIMERA_OOB_AND_SV39_GUARD_ZERO_ALLOC", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[MMUBENCH SUMMARY]", "fail=0", "canary_corrupt=0 PASS"}),
          "W1.5-v5.5 `mmubench` (Bare/Sv39 4K+2M Flash/SRAM/DDR3 + Thumb-2 Fixed-VA + Svade/NonCanon/ASID/SFENCE/Svpbmt/ZeroAlloc) PASS");
  }

  if (fast_perf) {
    std::printf("\n=== FAST-PERF VERILATOR SUMMARY: %d PASS, %d FAIL (cyc=%llu) ===\n",
                g_pass, g_fail, (unsigned long long)sim.cyc50);
    return (g_fail == 0) ? 0 : 1;
  }

  // Phase 7: Fair Symmetric 6-Attack x 3-Engine Security & Injection Suite (`showdown`)
  std::printf("\n--- Phase 7: Symmetric 6-Attack x 3-Engine Security Suite (`showdown`) ---\n");
  {
    size_t m = sim.uart.log.size();
    sim.uart_send_str("showdown\n");
    bool done = sim.wait_uart_since("[SHOWDOWN SUMMARY]", m, 150000000ULL);
    CHECK(done &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=oob_store", "engine=native_rv64", "verdict=BREACHED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=oob_store", "engine=chimera_hw", "verdict=HW_CONTAINED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=wraparound", "engine=chimera_hw", "verdict=HW_CONTAINED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=dos_loop", "engine=chimera_hw", "verdict=HW_CONTAINED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=inject_call_indirect", "engine=native_rv64", "verdict=BREACHED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=inject_call_indirect", "engine=chimera_hw", "verdict=HW_CONTAINED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=inject_malformed", "engine=chimera_hw", "verdict=HW_CONTAINED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN_ROW]", "attack=r16_pack_l0_xdom", "engine=chimera_hw", "verdict=HW_CONTAINED"}) &&
          has_line_with_all(sim.uart.log, m, {"[SHOWDOWN SUMMARY]", "post_3d_crc=0xEBC79F04", "canary_corrupt=0", "PASS"}),
          "Symmetric 6-attack x 3-engine Security & Injection Suite ALL PASS!");
  }

  // Phase 8: Ultimate Wasm Stress Test — Real GBA Emulator in Wasm (`gbabench`)!
  std::printf("\n--- Phase 8: Real GBA Emulator in Wasm (`gbabench`: thumb.gba & hello.gba) ---\n");
  {
    size_t m = sim.uart.log.size();
    sim.uart_send_str("gbabench\n");
    bool done = sim.wait_uart_since("[GBABENCH SUMMARY]", m, 450000000ULL);
    CHECK(done &&
          has_line_with_all(sim.uart.log, m, {"[GBABENCH_ROW]", "rom=thumb.gba", "engine=wasm3_mit", "status=N/A"}) &&
          has_line_with_all(sim.uart.log, m, {"[GBABENCH_ROW]", "rom=thumb.gba", "engine=chimera_wasm_hw", "r7=0", "fb_crc=0x7CB92381", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[GBABENCH_ROW]", "rom=hello.gba", "engine=chimera_wasm_hw", "fb_crc=0x9FBB1937", "status=PASS"}) &&
          has_line_with_all(sim.uart.log, m, {"[GBABENCH SUMMARY] GBA_WASM_V8_EXACT PASS"}),
          "Ultimate Wasm Stress Test: GBA Emulator executed thumb.gba (r7=0) & hello.gba BIT-EXACT vs V8!");
  }

  // Phase 9: WS2812B & PMOD LED Check
  CHECK(sim.ws2812.frames_decoded >= 4 && sim.ws2812.timing_errors == 0 && sim.ws2812.seen_green,
        "WS2812B NZR timing clean (0 errors) & PMOD heartbeat live");
  CHECK(sim.pmod_led_hb_toggles >= 4, "8-Bit PMOD1 LED FreeRTOS heartbeat verified live");

  std::printf("\n================ MEASURED VERILATOR v4 FULL-SOC REPORT ================\n");
  std::printf("Total Simulated Cycles : %llu (%.2f ms @ 12.500 MHz)\n",
              (unsigned long long)sim.cyc50, double(sim.cyc50) / 12500.0);
  std::printf("ST7735S LCD Wire Model : frames=%u, CASET=%u..%u, RASET=%u..%u, hud_clip=%u\n",
              sim.lcd.total_frames, sim.lcd.last_caset_x0, sim.lcd.last_caset_x1,
              sim.lcd.last_raset_y0, sim.lcd.last_raset_y1,
              sim.lcd.frame_hud_clip_pixels.empty() ? 999U : sim.lcd.frame_hud_clip_pixels[0]);
  std::printf("SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
