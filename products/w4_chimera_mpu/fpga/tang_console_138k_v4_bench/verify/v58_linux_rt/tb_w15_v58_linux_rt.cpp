// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v58_linux_rt/tb_w15_v58_linux_rt.cpp -- Lake Wingra v5.8 Suite C:
// Real OpenSBI M-Mode + Canonical High-Half Sv39 S-Mode Linux/RT-Linux
// (`PREEMPT_RT`) Boot, LR/SC M3-DMA Snoop, PLIC Ctx1 Nested Preemption,
// VPU Lazy VS/FS, & Chimera-Nano v3.2 U-Mode Container Co-Simulation Harness.
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <regex>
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
  bool prev_sck = false, prev_cs_n = true;
  int bit_cnt = 0, byte_idx = 0;
  uint8_t rx_byte = 0, cmd = 0, tx_byte = 0xFF;
  uint32_t addr = 0;
  bool miso_out = true;

  explicit SpiFlashModel(size_t sz) : mem(sz, 0xFF) {}

  bool load_at(const char* path, size_t off) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return false;
    size_t sz = size_t(f.tellg());
    f.seekg(0, std::ios::beg);
    if (off + sz > mem.size()) return false;
    f.read(reinterpret_cast<char*>(mem.data() + off), std::streamsize(sz));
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
          tx_byte = mem[addr % mem.size()];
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

struct UartRx {
  int div;
  int st = 0, cnt = 0, bit = 0;
  uint8_t cur = 0, prev = 1;
  std::string log;

  explicit UartRx(int d) : div(d) {}

  void step(uint8_t txp) {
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
        }
        st = 0;
      }
    }
    prev = txp;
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
  const char* sbi_bin  = (argc >= 2) ? argv[1] : "/tmp/v58_verif_sys/v58_linux_rt/opensbi_m.bin";
  const char* kern_bin = (argc >= 3) ? argv[2] : "/tmp/v58_verif_sys/v58_linux_rt/linux_rt_s.bin";
  const char* json_out = (argc >= 4) ? argv[3] : nullptr;

  SpiFlashModel flash(4 * 1024 * 1024);
  if (!flash.load_at(sbi_bin, 0x000000U) || !flash.load_at(kern_bin, 0x010000U)) {
    std::fprintf(stderr, "FATAL: failed to load Suite C binaries (%s, %s)\n", sbi_bin, kern_bin);
    return 2;
  }

  Vtang_console_138k_soc_top dut;
  UartRx uart(SIM_UART_BAUD_DIV);

  dut.sys_clk           = 0;
  dut.sim_usb_clk_48m   = 0;
  dut.sim_ext_rst       = 1;
  dut.btn_a_n           = 1;
  dut.btn_b_n           = 1;
  dut.rxp               = 1;
  dut.flash_miso        = 1;
  dut.usb_dp            = 1;
  dut.usb_dn            = 0;
  dut.hpio_ui_in_i      = 0x10;
  dut.hpio_uio_in_i     = 0xFF;
  dut.soc_ext_irq_i     = 0;
  dut.ext_dma_awvalid_i = 0;
  dut.ext_dma_awaddr_i  = 0;
  dut.ext_dma_awlen_i   = 0;
  dut.ext_dma_awsize_i  = 3;
  dut.ext_dma_awburst_i = 1;
  dut.ext_dma_wvalid_i  = 0;
  dut.ext_dma_wdata_i   = 0;
  dut.ext_dma_wstrb_i   = 0;
  dut.ext_dma_wlast_i   = 0;
  dut.ext_dma_bready_i  = 1;
  dut.eval();

  uint64_t cyc = 0;
  // M3 External Write-DMA Injector state (triggered once when pmod_led == 0xD3)
  int dma_st = 0; // 0=idle, 1=send_aw_w, 2=wait_b, 3=done
  bool dma_aw_hs = false, dma_w_hs = false;
  bool dma_done = false;
  uint64_t snoop_invs_at_end = 0;

  // Asynchronous PLIC Source ID 9 (`soc_ext_irq_i[0]`) injector synchronized to mtime % 512 == 0
  bool plic_irq9_asserted = false;
  uint64_t plic_irq9_count = 0;

  auto step_cycle = [&]() {
    // 1) M3 External Write-DMA injector on pmod_led == 0xD3 (PA = 0x4021_0000)
    if (dma_st == 0 && dut.pmod_led == 0xD3U) {
      dma_st = 1; dma_aw_hs = false; dma_w_hs = false;
    }
    if (dma_st == 1) {
      dut.ext_dma_awvalid_i = dma_aw_hs ? 0 : 1;
      dut.ext_dma_awaddr_i  = 0x0000000040210000ULL;
      dut.ext_dma_awlen_i   = 0;
      dut.ext_dma_awsize_i  = 3;
      dut.ext_dma_awburst_i = 1;
      dut.ext_dma_wvalid_i  = dma_w_hs ? 0 : 1;
      dut.ext_dma_wdata_i   = 0xDEADBEEFCAFEBABEULL;
      dut.ext_dma_wstrb_i   = 0xFF;
      dut.ext_dma_wlast_i   = 1;
    } else {
      dut.ext_dma_awvalid_i = 0;
      dut.ext_dma_wvalid_i  = 0;
    }

    // 2) Async PLIC ID 9 injector when pmod_led == 0xC4 (assert at exact mtime % 512 == 0,
    //    deassert when kernel ACKs by writing pmod_led == 0xC5!)
    uint64_t cur_mtime = dut.rootp->tang_console_138k_soc_top__DOT__u_clint__DOT__mtime_q;
    if (dut.pmod_led == 0xC4U) {
      if (!plic_irq9_asserted && ((cur_mtime & 511ULL) == 0ULL)) {
        plic_irq9_asserted = true;
        plic_irq9_count++;
      }
    } else if (dut.pmod_led == 0xC5U || dut.pmod_led == 0x00U) {
      plic_irq9_asserted = false;
    }
    dut.soc_ext_irq_i = plic_irq9_asserted ? 1U : 0U;

    // Evaluate combinational AXI ready/valid BEFORE rising clock edge (Verilator AXI rule!)
    dut.eval();
    bool aw_hs_pre = (dma_st == 1) && !dma_aw_hs && (dut.ext_dma_awvalid_i != 0) && (dut.ext_dma_awready_o != 0);
    bool w_hs_pre  = (dma_st == 1) && !dma_w_hs  && (dut.ext_dma_wvalid_i  != 0) && (dut.ext_dma_wready_o  != 0);
    bool b_hs_pre  = (dma_st == 2) && (dut.ext_dma_bvalid_o != 0) && (dut.ext_dma_bready_i != 0);

    dut.sys_clk         = 1;
    dut.sim_usb_clk_48m = 1;
    dut.eval();

    if (dma_st == 1) {
      if (aw_hs_pre) dma_aw_hs = true;
      if (w_hs_pre)  dma_w_hs  = true;
      if (dma_aw_hs && dma_w_hs) dma_st = 2;
    } else if (dma_st == 2) {
      if (b_hs_pre) {
        dma_st = 3;
        dma_done = true;
      }
    }

    bool m_fl = flash.step(dut.flash_cs_n != 0, dut.flash_sck != 0, dut.flash_mosi != 0);
    dut.flash_miso = m_fl ? 1 : 0;
    uart.step(dut.txp);

    dut.sys_clk         = 0;
    dut.sim_usb_clk_48m = 0;
    dut.eval();
    ++cyc;
  };

  for (int i = 0; i < 16; ++i) step_cycle();
  dut.sim_ext_rst = 0;

  bool done = false;
  const uint64_t max_cyc = 4000000ULL;
  while (cyc < max_cyc) {
    step_cycle();
    if ((cyc & 0xFFULL) == 0ULL) {
      size_t p = uart.log.find("[V58_C_DONE]");
      if (p != std::string::npos && uart.log.find('\n', p) != std::string::npos) {
        for (int k = 0; k < 400; ++k) step_cycle();
        done = true;
        break;
      }
    }
  }
  snoop_invs_at_end = dut.ext_dma_snoop_invs_o;

  std::printf("\n==========================================================================\n");
  std::printf(" Lake Wingra v5.8 Suite C OpenSBI + Sv39 Linux-RT Verification (cyc=%llu)\n",
              (unsigned long long)cyc);
  std::printf("==========================================================================\n");

  CHECK(done, "OpenSBI + High-Half Sv39 Linux-RT reached [V58_C_DONE] cleanly");
  CHECK(dma_done && snoop_invs_at_end >= 1ULL,
        "M3 External Write-DMA completed B-handshake & issued hardware L1D/L0/LR snoop-invalidate");

  const char* req_chks[] = {
    "C0_OPENSBI_MISA_IDS",
    "C1_SV39_HIGH_HALF_2M_BOOT",
    "C1_RDTIME_CLINT_SVPBMT_IO",
    "C1_WFI_WAKE_WITH_SIE0",
    "C2A_LR_SC_HIGH_HALF_SUCCESS",
    "C2B_LR_SC_CLEARED_ON_TRAP",
    "C2C_LR_SC_CLEARED_ON_M3_DMA",
    "C2D_P0_SC_FAULT_RO_UNMAP_USONLY",
    "C3_PLIC_SMODE_PRIO_AND_NESTED_PREEMPT",
    "C4A_P1_VS_DIRTY_VSE_CLEAN_ALU_DIRTY",
    "C4B_P0_VFP_FS_OFF_TRAP_AND_DIRTY",
    "C4C_P2_UCSR_PRIV_ISOLATION",
    "C4D_UMODE_VPU_LAZY_VS_COEXEC",
    "C4E_UMODE_EBPF_SV39_ASID_UOC",
    "C4F_UMODE_WASM_SV39_CONTAINER",
    "C4G_PREEMPT_RT_LATENCY_BOUNDED"
  };
  for (const char* c : req_chks) {
    std::string msg = std::string("Linux-RT Check PASS: ") + c;
    CHECK(has_line_with(uart.log, {"[V58_C_CHK]", std::string("name=") + c, "status=PASS"}), msg.c_str());
  }
  CHECK(has_line_with(uart.log, {"[V58_C_DONE]", "fail=0"}), "Linux-RT kernel summary reported fail=0");

  // Parse real measured PREEMPT_RT latency line for JSON signoff
  uint64_t t_n=0, t_min=0, t_avg=0, t_p99=0, t_max=0;
  uint64_t p_n=0, p_min=0, p_avg=0, p_p99=0, p_max=0, uoc_h=0;
  std::smatch m;
  std::regex re(
      "\\[V58_C_LAT\\] timer_n=(\\d+) timer_min=(\\d+) timer_avg=(\\d+) timer_p99=(\\d+) timer_max=(\\d+)"
      " plic_n=(\\d+) plic_min=(\\d+) plic_avg=(\\d+) plic_p99=(\\d+) plic_max=(\\d+) uoc_hits=(\\d+)");
  bool lat_parsed = std::regex_search(uart.log, m, re);
  if (lat_parsed) {
    t_n   = std::stoull(m[1]); t_min = std::stoull(m[2]); t_avg = std::stoull(m[3]);
    t_p99 = std::stoull(m[4]); t_max = std::stoull(m[5]);
    p_n   = std::stoull(m[6]); p_min = std::stoull(m[7]); p_avg = std::stoull(m[8]);
    p_p99 = std::stoull(m[9]); p_max = std::stoull(m[10]);
    uoc_h = std::stoull(m[11]);
  }
  CHECK(lat_parsed && t_n == 32ULL && p_n == 16ULL,
        "Parsed 32 PREEMPT_RT timer & 16 PLIC S-mode wake latency samples");

  std::printf("SUMMARY [V58_SUITE_C_LINUX_RT]: %d PASS, %d FAIL (cyc=%llu, timer=%llu/%llu/%llu/%llu, plic=%llu/%llu/%llu/%llu)\n",
              g_pass, g_fail, (unsigned long long)cyc,
              (unsigned long long)t_min, (unsigned long long)t_avg,
              (unsigned long long)t_p99, (unsigned long long)t_max,
              (unsigned long long)p_min, (unsigned long long)p_avg,
              (unsigned long long)p_p99, (unsigned long long)p_max);

  if (json_out) {
    std::ofstream jf(json_out);
    if (jf) {
      jf << "{\n"
         << "  \"suite\": \"tb_w15_v58_linux_rt\",\n"
         << "  \"pass\": " << g_pass << ",\n"
         << "  \"fail\": " << g_fail << ",\n"
         << "  \"cycles\": " << cyc << ",\n"
         << "  \"m3_dma_snoop_invalidates\": " << snoop_invs_at_end << ",\n"
         << "  \"umode_ebpf_asid_uoc_hits\": " << uoc_h << ",\n"
         << "  \"preempt_rt_timer_latency_cycles\": {\n"
         << "    \"samples\": " << t_n << ", \"min\": " << t_min << ", \"avg\": " << t_avg
         << ", \"p99\": " << t_p99 << ", \"max\": " << t_max << "\n"
         << "  },\n"
         << "  \"preempt_rt_plic_seip_latency_cycles\": {\n"
         << "    \"samples\": " << p_n << ", \"min\": " << p_min << ", \"avg\": " << p_avg
         << ", \"p99\": " << p_p99 << ", \"max\": " << p_max << "\n"
         << "  }\n"
         << "}\n";
    }
  }

  return (g_fail == 0) ? 0 : 1;
}
