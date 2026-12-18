// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_vcu1525_harness.cpp -- Stage 1 End-to-End Verilator PCIe/JTAG AXI BFM
// Verification Testbench for the Reusable Xilinx VCU1525 Platform + Certified
// W1.5 v5.6 (`Lake Wingra`, commit `1055c517`) DUT.
//
// Modes:
//   1. Default (`./sim_vcu1525 --diag <fw_vcu1525_diag.bin>`):
//      Runs all 5 mandatory platform subsystem gates purely through the Host
//      `s_axil_*` (32-bit Control BAR) and `s_axi_*` (64-bit Bulk DMA) BFMs:
//        - Gate A: Identity, SYSMONE4 ADC/millidegree conversion & <=85C clamp
//        - Gate B: 4 MiB UltraRAM Main RAM + 1 MiB XIP Flash + 1 MiB PSRAM +
//                  BootROM INCR burst DMA + OOB DECERR + BAR0 Indirect Window
//        - Gate C: Hardware N-cycle single-stepper + 1024-entry PC/AXI trace
//        - Gate D: Full W1.5 v5.6 boot from Emulated XIP Flash with wait-state
//                  latency injection, Coherent CS1# PSRAM dirty flush, Virtual
//                  UART RX/TX POP4, Virtual GPIO button/LED/WS2812 loopback,
//                  Virtual ST7735S LCD DMA framebuffer capture, and live
//                  128-burst (512-word / 4 KiB) M3 External Write-DMA Hardware
//                  Snoop Coherence (`0` stale reads!)
//        - Gate E: SYSMONE4 >= 85.0 C soft thermal trip -> immediate BUFGCE
//                  clock gate + DUT reset hold + sticky latch + hysteresis
//                  rejection at 78 C + clean cooldown recovery at 32 C!
//   2. Full W1.5 Benchmark Mode (`./sim_vcu1525 --bench <fw_v55_sv39_bench.bin>`):
//      Preloads W1.5 CoreMark 1.0 + Dhrystone 2.2 (Native RV64 + Chimera Thumb-2
//      + Chimera Wasm in Bare & Sv39 MMU modes) over Host `s_axi_*` into
//      Emulated XIP Flash, boots W1.5, streams Virtual UART `POP4`, and verifies
//      all 12/12 golden signatures (`[V55_BENCH_DONE] pass=12 fail=0`)!
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "verilated.h"
#include "Vvcu_sim_top.h"

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, ...)                                                       \
  do {                                                                         \
    char _msg[512];                                                            \
    std::snprintf(_msg, sizeof(_msg), __VA_ARGS__);                            \
    if (cond) {                                                                \
      ++g_pass;                                                                \
      std::printf("  [PASS] %s\n", _msg);                                      \
    } else {                                                                   \
      ++g_fail;                                                                \
      std::fprintf(stderr, "  [FAIL] %s (line %d)\n", _msg, __LINE__);         \
    }                                                                          \
  } while (0)

// Control BAR register offsets (matches `vcu1525_ctl.py` & RTL)
static constexpr uint32_t REG_MAGIC           = 0x0000;
static constexpr uint32_t REG_CAPABILITIES    = 0x001C;
static constexpr uint32_t REG_DUT_CTRL        = 0x0020;
static constexpr uint32_t REG_DUT_STATUS      = 0x0024;
static constexpr uint32_t REG_DUT_STEP        = 0x0028;
static constexpr uint32_t REG_MEM_LAT_CFG     = 0x002C;
static constexpr uint32_t REG_SYSMON_TEMP_RAW = 0x0030;
static constexpr uint32_t REG_SYSMON_TEMP_MC  = 0x0034;
static constexpr uint32_t REG_THERMAL_STATUS  = 0x0040;
static constexpr uint32_t REG_THERMAL_ACK_CFG = 0x0044;
static constexpr uint32_t REG_ARCH_PC_LO      = 0x0048;
static constexpr uint32_t REG_MCYCLE_LO       = 0x0050;
static constexpr uint32_t REG_MINSTRET_LO     = 0x0058;
static constexpr uint32_t REG_XIP_PSRAM_WB_LO = 0x00B0;
static constexpr uint32_t REG_SNOOP_INVS_LO   = 0x00B8;
static constexpr uint32_t REG_IND_ADDR        = 0x0100;
static constexpr uint32_t REG_IND_CTRL        = 0x0104;
static constexpr uint32_t REG_IND_DATA_LO     = 0x0108;
static constexpr uint32_t REG_IND_DATA_HI     = 0x010C;
static constexpr uint32_t REG_TRACE_STATUS    = 0x0204;
static constexpr uint32_t REG_TRACE_W0_BASE   = 0x4000;

static constexpr uint32_t REG_VUART_STATUS    = 0x10000;
static constexpr uint32_t REG_VUART_TX_POP    = 0x10004;
static constexpr uint32_t REG_VUART_TX_POP4   = 0x10008;
static constexpr uint32_t REG_VUART_RX_PUSH   = 0x1000C;
static constexpr uint32_t REG_VGPIO_IN        = 0x10020;
static constexpr uint32_t REG_VGPIO_OUT       = 0x10024;
static constexpr uint32_t REG_VWS2812_LED0    = 0x10028;
static constexpr uint32_t REG_VWS2812_LED1    = 0x1002C;
static constexpr uint32_t REG_VLCD_STATUS     = 0x10030;
static constexpr uint32_t REG_VLCD_FB_BASE    = 0x20000;

static constexpr uint32_t REG_DMA_CTRL        = 0x18000;
static constexpr uint32_t REG_DMA_BASE_LO     = 0x18008;
static constexpr uint32_t REG_DMA_BASE_HI     = 0x1800C;
static constexpr uint32_t REG_DMA_BURST_CFG   = 0x18010;
static constexpr uint32_t REG_DMA_STRIDE_GAP  = 0x18014;
static constexpr uint32_t REG_DMA_SEED_LO     = 0x18018;
static constexpr uint32_t REG_DMA_SEED_HI     = 0x1801C;
static constexpr uint32_t REG_DMA_BEATS_DONE  = 0x18024;
static constexpr uint32_t REG_DMA_BURSTS_DONE = 0x18028;
static constexpr uint32_t REG_DMA_SNOOP_DELTA = 0x1802C;

struct VcuHarnessBfm {
  Vvcu_sim_top dut;
  uint64_t cyc = 0;

  VcuHarnessBfm() {
    dut.clk_sys_i           = 0;
    dut.sys_rst_i           = 1;
    dut.s_axil_awvalid_i    = 0;
    dut.s_axil_awaddr_i     = 0;
    dut.s_axil_wvalid_i     = 0;
    dut.s_axil_wdata_i      = 0;
    dut.s_axil_wstrb_i      = 0xF;
    dut.s_axil_bready_i     = 0;
    dut.s_axil_arvalid_i    = 0;
    dut.s_axil_araddr_i     = 0;
    dut.s_axil_rready_i     = 0;
    dut.s_axi_awvalid_i     = 0;
    dut.s_axi_awaddr_i      = 0;
    dut.s_axi_awlen_i       = 0;
    dut.s_axi_wvalid_i      = 0;
    dut.s_axi_wdata_i       = 0;
    dut.s_axi_wstrb_i       = 0xFF;
    dut.s_axi_wlast_i       = 0;
    dut.s_axi_bready_i      = 0;
    dut.s_axi_arvalid_i     = 0;
    dut.s_axi_araddr_i      = 0;
    dut.s_axi_arlen_i       = 0;
    dut.s_axi_rready_i      = 0;
    dut.usb_uart_rxd_i      = 1;
    dut.sim_inject_en_i     = 0;
    dut.sim_temp_adc16_i    = 0x9C72; // 31.0 C
    dut.sim_vccint_adc16_i  = 0x4888; // 0.85 V
    dut.sim_vccaux_adc16_i  = 0x9999; // 1.80 V
    dut.sim_vccbram_adc16_i = 0x4888; // 0.85 V
    dut.sim_ot_i            = 0;
    dut.eval();
  }

  void tick(int n = 1) {
    for (int i = 0; i < n; ++i) {
      dut.clk_sys_i = 0;
      dut.eval();
      dut.clk_sys_i = 1;
      dut.eval();
      ++cyc;
    }
  }

  void reset_platform() {
    dut.sys_rst_i = 1;
    tick(16);
    dut.sys_rst_i = 0;
    tick(64); // allow SYSMON DRP sequencer initial sample
  }

  // 32-bit AXI4-Lite Control BAR Read
  uint32_t axil_read32(uint32_t addr) {
    dut.s_axil_araddr_i  = addr;
    dut.s_axil_arvalid_i = 1;
    dut.s_axil_rready_i  = 1;
    bool ar_done = false;
    uint32_t rdata = 0;
    for (int t = 0; t < 500; ++t) {
      dut.clk_sys_i = 0;
      dut.eval();
      bool ar_hs = dut.s_axil_arvalid_i && dut.s_axil_arready_o;
      bool r_hs  = dut.s_axil_rvalid_o  && dut.s_axil_rready_i;
      if (r_hs) rdata = dut.s_axil_rdata_o;
      dut.clk_sys_i = 1;
      dut.eval();
      ++cyc;
      if (ar_hs) { dut.s_axil_arvalid_i = 0; ar_done = true; }
      if (r_hs && ar_done) {
        dut.s_axil_rready_i = 0;
        return rdata;
      }
    }
    std::fprintf(stderr, "FATAL: AXIL read timeout @ 0x%08X\n", addr);
    std::exit(2);
  }

  // 32-bit AXI4-Lite Control BAR Write
  void axil_write32(uint32_t addr, uint32_t data) {
    dut.s_axil_awaddr_i  = addr;
    dut.s_axil_awvalid_i = 1;
    dut.s_axil_wdata_i   = data;
    dut.s_axil_wstrb_i   = 0xF;
    dut.s_axil_wvalid_i  = 1;
    dut.s_axil_bready_i  = 1;
    bool aw_done = false, w_done = false;
    for (int t = 0; t < 500; ++t) {
      dut.clk_sys_i = 0;
      dut.eval();
      bool aw_hs = dut.s_axil_awvalid_i && dut.s_axil_awready_o;
      bool w_hs  = dut.s_axil_wvalid_i  && dut.s_axil_wready_o;
      bool b_hs  = dut.s_axil_bvalid_o  && dut.s_axil_bready_i;
      dut.clk_sys_i = 1;
      dut.eval();
      ++cyc;
      if (aw_hs) { dut.s_axil_awvalid_i = 0; aw_done = true; }
      if (w_hs)  { dut.s_axil_wvalid_i  = 0; w_done  = true; }
      if (b_hs && aw_done && w_done) {
        dut.s_axil_bready_i = 0;
        return;
      }
    }
    std::fprintf(stderr, "FATAL: AXIL write timeout @ 0x%08X\n", addr);
    std::exit(2);
  }

  uint64_t read64_shadowed(uint32_t lo_addr) {
    uint64_t lo = axil_read32(lo_addr);
    uint64_t hi = axil_read32(lo_addr + 4);
    return (hi << 32) | lo;
  }

  // 64-bit AXI4 Bulk Memory INCR Burst Write (1..256 beats)
  uint8_t axi_write_burst(uint32_t addr, const std::vector<uint64_t>& words) {
    const size_t n = words.size();
    dut.s_axi_awaddr_i  = addr;
    dut.s_axi_awlen_i   = uint8_t(n - 1);
    dut.s_axi_awvalid_i = 1;
    dut.s_axi_bready_i  = 1;

    // Wait AW handshake first
    for (int t = 0; t < 1000; ++t) {
      dut.clk_sys_i = 0;
      dut.eval();
      bool aw_hs = dut.s_axi_awvalid_i && dut.s_axi_awready_o;
      dut.clk_sys_i = 1;
      dut.eval();
      ++cyc;
      if (aw_hs) { dut.s_axi_awvalid_i = 0; break; }
    }

    // Stream W beats
    for (size_t i = 0; i < n; ++i) {
      dut.s_axi_wdata_i  = words[i];
      dut.s_axi_wstrb_i  = 0xFF;
      dut.s_axi_wlast_i  = (i + 1 == n) ? 1 : 0;
      dut.s_axi_wvalid_i = 1;
      for (int t = 0; t < 1000; ++t) {
        dut.clk_sys_i = 0;
        dut.eval();
        bool w_hs = dut.s_axi_wvalid_i && dut.s_axi_wready_o;
        bool b_hs = dut.s_axi_bvalid_o && dut.s_axi_bready_i;
        uint8_t br = dut.s_axi_bresp_o;
        dut.clk_sys_i = 1;
        dut.eval();
        ++cyc;
        if (w_hs) {
          dut.s_axi_wvalid_i = 0;
          dut.s_axi_wlast_i  = 0;
          if (b_hs && (i + 1 == n)) {
            dut.s_axi_bready_i = 0;
            return br;
          }
          break;
        }
      }
    }

    for (int t = 0; t < 1000; ++t) {
      dut.clk_sys_i = 0;
      dut.eval();
      bool b_hs = dut.s_axi_bvalid_o && dut.s_axi_bready_i;
      uint8_t br = dut.s_axi_bresp_o;
      dut.clk_sys_i = 1;
      dut.eval();
      ++cyc;
      if (b_hs) {
        dut.s_axi_bready_i = 0;
        return br;
      }
    }
    std::fprintf(stderr, "FATAL: AXI burst write B timeout @ 0x%08X\n", addr);
    std::exit(2);
  }

  // 64-bit AXI4 Bulk Memory INCR Burst Read (1..256 beats)
  uint8_t axi_read_burst(uint32_t addr, size_t n, std::vector<uint64_t>& out) {
    out.clear();
    out.reserve(n);
    dut.s_axi_araddr_i  = addr;
    dut.s_axi_arlen_i   = uint8_t(n - 1);
    dut.s_axi_arvalid_i = 1;
    dut.s_axi_rready_i  = 1;
    bool ar_done = false;
    uint8_t worst_resp = 0;

    for (int t = 0; t < 4000; ++t) {
      dut.clk_sys_i = 0;
      dut.eval();
      bool ar_hs = dut.s_axi_arvalid_i && dut.s_axi_arready_o;
      bool r_hs  = dut.s_axi_rvalid_o  && dut.s_axi_rready_i;
      uint64_t rd = dut.s_axi_rdata_o;
      uint8_t  rr = dut.s_axi_rresp_o;
      bool     rl = dut.s_axi_rlast_o;
      dut.clk_sys_i = 1;
      dut.eval();
      ++cyc;
      if (ar_hs) { dut.s_axi_arvalid_i = 0; ar_done = true; }
      if (r_hs) {
        out.push_back(rd);
        if (rr > worst_resp) worst_resp = rr;
        if (rl && ar_done) {
          dut.s_axi_rready_i = 0;
          return worst_resp;
        }
      }
    }
    std::fprintf(stderr, "FATAL: AXI burst read timeout @ 0x%08X\n", addr);
    std::exit(2);
  }

  bool load_binary_file(const char* path, uint32_t base_addr) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> raw((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    while (raw.size() & 7u) raw.push_back(0xFF);
    const size_t total_words = raw.size() / 8;
    size_t idx = 0;
    while (idx < total_words) {
      uint32_t cur_pa = base_addr + uint32_t(idx * 8);
      size_t max_4k = (0x1000u - (cur_pa & 0xFFFu)) / 8u;
      size_t chunk  = std::min<size_t>({size_t(128), max_4k, total_words - idx});
      std::vector<uint64_t> burst(chunk);
      std::memcpy(burst.data(), raw.data() + idx * 8, chunk * 8);
      if (axi_write_burst(cur_pa, burst) != 0) return false;
      idx += chunk;
    }
    return true;
  }

  void drain_vuart(std::string& log_out, bool echo = true) {
    uint32_t st = axil_read32(REG_VUART_STATUS);
    uint32_t avail = st & 0xFFFu;
    while (avail >= 4) {
      uint32_t w = axil_read32(REG_VUART_TX_POP4);
      for (int b = 0; b < 4; ++b) {
        char c = static_cast<char>((w >> (b * 8)) & 0xFFu);
        if (c != '\r') {
          log_out.push_back(c);
          if (echo) { std::putchar(c); }
        }
      }
      avail -= 4;
    }
    while (avail > 0) {
      uint32_t w = axil_read32(REG_VUART_TX_POP);
      if (w & 0x80000000u) {
        char c = static_cast<char>(w & 0xFFu);
        if (c != '\r') {
          log_out.push_back(c);
          if (echo) { std::putchar(c); }
        }
      }
      --avail;
    }
    if (echo) std::fflush(stdout);
  }
};

static int run_diag_suite(VcuHarnessBfm& bfm, const char* diag_bin) {
  std::printf("\n====================================================================\n");
  std::printf(" STAGE 1: Full VCU1525 Platform + Certified W1.5 v5.6 BFM Suite\n");
  std::printf("====================================================================\n");

  bfm.reset_platform();

  // --------------------------------------------------------------------------
  // Gate A: Identity, SYSMONE4 Telemetry & Mandatory <= 85.0 C Threshold Clamp
  // --------------------------------------------------------------------------
  uint32_t magic = bfm.axil_read32(REG_MAGIC);
  uint32_t caps  = bfm.axil_read32(REG_CAPABILITIES);
  int32_t  t_mc  = static_cast<int32_t>(bfm.axil_read32(REG_SYSMON_TEMP_MC));
  uint32_t th_st = bfm.axil_read32(REG_THERMAL_STATUS);

  CHECK(magic == 0x56435531u, "Control BAR MAGIC == 0x56435531 ('VCU1')");
  // Verify `vcu_host_router` 64-bit `s_full` (`jtag_axi` / `xdma M_AXI`) access to Control BAR
  // at BOTH even (`0x0000` MAGIC) and odd (`0x0004` VERSION) 32-bit lanes!
  std::vector<uint64_t> ctrl_via_full;
  CHECK(bfm.axi_read_burst(0x00000004u, 1, ctrl_via_full) == 0 &&
        ((ctrl_via_full[0] >> 32) & 0xFFFFFFFFULL) == 0x00010056ULL &&
        (ctrl_via_full[0] & 0xFFFFFFFFULL) == 0x00010056ULL,
        "vcu_host_router 64-bit JTAG-AXI/M_AXI read of Control BAR +0x0004 == 0x00010056");
  CHECK(((caps >> 8) & 0xFFu) == 4u && ((caps >> 16) & 0xFFu) == 2u,
        "Emulated storage capabilities report 4 MiB Main RAM + 2 MiB Flash/PSRAM");
  CHECK(t_mc >= 30800 && t_mc <= 31200,
        "SYSMONE4 hardware millidegree readout = %d mC (~31.0 C idle)", t_mc);
  CHECK((th_st & 0xFFFFu) == 0xB794u && ((th_st >> 19) & 1u) == 1u,
        "SYSMONE4 default soft guard = 0xB794 (85.0 C) and DRP EOC active");

  // Attempt illegal raise to 93.0 C (0xBC00) -> MUST clamp at 0xB794 (85.0 C)!
  bfm.axil_write32(REG_THERMAL_ACK_CFG, 0x5448BC00u);
  uint32_t clamped = bfm.axil_read32(REG_THERMAL_STATUS) & 0xFFFFu;
  CHECK(clamped == 0xB794u, "Attempt to raise thermal guard > 85.0 C clamped to 0x%04X", clamped);

  // --------------------------------------------------------------------------
  // Gate B: Bulk AXI4 DMA to 4 MiB RAM / 1 MiB Flash / 1 MiB PSRAM + OOB + Indirect
  // --------------------------------------------------------------------------
  std::vector<uint64_t> pat16(16), rd16;
  for (size_t i = 0; i < 16; ++i) pat16[i] = 0xA5A5000000000000ULL | (i * 0x11111111ULL);
  CHECK(bfm.axi_write_burst(0x403FF000u, pat16) == 0, "4 MiB Main RAM top-page 16-beat burst write OKAY");
  CHECK(bfm.axi_read_burst(0x403FF000u, 16, rd16) == 0 && rd16 == pat16,
        "4 MiB Main RAM top-page 16-beat burst readback exact match");

  // OOB past 4 MiB (0x4040_0000) -> must return DECERR (3)!
  CHECK(bfm.axi_read_burst(0x40400000u, 1, rd16) == 3,
        "Main RAM OOB read @ 0x4040_0000 returns clean AXI DECERR (2'b11)");

  // Driverless BAR0 Indirect Memory Window (`0x0100..0x010C`) test on PSRAM `0x3000_0100`
  bfm.axil_write32(REG_IND_ADDR, 0x30000100u);
  bfm.axil_write32(REG_IND_CTRL, 0x1u);
  bfm.axil_write32(REG_IND_DATA_LO, 0xCAFEBABEu);
  bfm.axil_write32(REG_IND_DATA_HI, 0xDEADBEEFu);
  bfm.tick(16);
  CHECK(bfm.axi_read_burst(0x30000100u, 1, rd16) == 0 && rd16[0] == 0xDEADBEEFCAFEBABEULL,
        "Driverless BAR0 Indirect Memory Window 64-bit write -> PSRAM verified via AXI4 DMA");

  // --------------------------------------------------------------------------
  // Gate C: Load `fw_vcu1525_diag.bin` to XIP Flash + Hardware N-Cycle Single-Step & Trace
  // --------------------------------------------------------------------------
  CHECK(bfm.load_binary_file(diag_bin, 0x20000000u), "Preloaded %s into Emulated XIP Flash (0x2000_0000)", diag_bin);

  // Configure realistic wait states: RAM=2, Flash=4, PSRAM=3
  bfm.axil_write32(REG_MEM_LAT_CFG, (3u << 16) | (4u << 8) | 2u);
  // Pulse synchronous reset while running clock briefly, then halt out of reset
  bfm.axil_write32(REG_DUT_CTRL, 0x307u); // soft_rst=1, run_en=1, fast_uart=1, clr_pmu=1, xip_flush=1
  bfm.tick(32);
  bfm.axil_write32(REG_DUT_CTRL, 0x004u); // soft_rst=0, run_en=0 (HALTED!)
  bfm.tick(16);

  uint64_t cyc_before = bfm.read64_shadowed(REG_MCYCLE_LO);
  bfm.tick(100);
  uint64_t cyc_still  = bfm.read64_shadowed(REG_MCYCLE_LO);
  CHECK(cyc_before == cyc_still, "BUFGCE clock-gate halt freezes DUT mcycle (%llu)", (unsigned long long)cyc_still);

  // Single-step exact 40 cycles!
  bfm.axil_write32(REG_DUT_STEP, 40u);
  bfm.tick(120);
  uint64_t cyc_step40 = bfm.read64_shadowed(REG_MCYCLE_LO);
  uint64_t pc_step40  = bfm.read64_shadowed(REG_ARCH_PC_LO);
  uint32_t tr_st      = bfm.axil_read32(REG_TRACE_STATUS);
  CHECK(cyc_step40 == cyc_before + 40ULL,
        "Exact 40-cycle hardware burst single-step: mcycle %llu -> %llu (PC=0x%llX)",
        (unsigned long long)cyc_before, (unsigned long long)cyc_step40, (unsigned long long)pc_step40);
  CHECK(((tr_st >> 16) & 0x7FFu) > 0u,
        "1024-entry PC/AXI trace ring buffer captured %u entries during single-step",
        (tr_st >> 16) & 0x7FFu);

  // --------------------------------------------------------------------------
  // Gate D: Full W1.5 v5.6 Execution: PSRAM WB, Virtual UART, GPIO, LCD, & M3 Snoop Coherence!
  // --------------------------------------------------------------------------
  std::string uart_log;
  bfm.axil_write32(REG_DUT_CTRL, 0x006u); // run_en=1, fast_uart=1

  bool saw_ready = false;
  for (int iter = 0; iter < 4000 && !saw_ready; ++iter) {
    bfm.tick(100);
    bfm.drain_vuart(uart_log);
    if (uart_log.find("READY_FOR_HOST") != std::string::npos) saw_ready = true;
  }
  CHECK(saw_ready, "W1.5 booted from Emulated XIP Flash and reached READY_FOR_HOST");
  CHECK(uart_log.find("PSRAM_ERR=0") != std::string::npos, "W1.5 CS1# QSPI PSRAM coherent R/W + flush err == 0");

  uint64_t psram_wb_cnt = bfm.read64_shadowed(REG_XIP_PSRAM_WB_LO);
  CHECK(psram_wb_cnt >= 16ULL, "32 KiB XIP/PSRAM cache committed %llu dirty 32B lines to Emulated PSRAM",
        (unsigned long long)psram_wb_cnt);

  // Verify Virtual LCD captured DMA pixels (`0x0002_0000`)
  uint32_t lcd_st = bfm.axil_read32(REG_VLCD_STATUS);
  uint32_t fb_w0  = bfm.axil_read32(REG_VLCD_FB_BASE + 0);
  uint32_t fb_w1  = bfm.axil_read32(REG_VLCD_FB_BASE + 4);
  uint64_t fb_dw0 = (uint64_t(fb_w1) << 32) | fb_w0;
  CHECK(((lcd_st >> 16) & 0xFFFFu) == 1u && fb_dw0 == 0xF80007E0001FFFFFULL,
        "Virtual ST7735S LCD BRAM captured M2 DMA pixels (dw0=0x%016llX)", (unsigned long long)fb_dw0);

  // Send Virtual UART RX byte 'G' and press Virtual Pushbutton A + check WS2812
  bfm.axil_write32(REG_VUART_RX_PUSH, uint32_t('G'));
  bfm.axil_write32(REG_VGPIO_IN, 0x1u); // press btn_a
  for (int iter = 0; iter < 500; ++iter) {
    bfm.tick(50);
    bfm.drain_vuart(uart_log);
    if (uart_log.find("GPIO_LOOPBACK=0xA5") != std::string::npos) break;
  }
  uint32_t gpio_out = bfm.axil_read32(REG_VGPIO_OUT);
  uint32_t ws0      = bfm.axil_read32(REG_VWS2812_LED0) & 0xFFFFFFu;
  uint32_t ws1      = bfm.axil_read32(REG_VWS2812_LED1) & 0xFFFFFFu;
  CHECK(uart_log.find("RX_ECHO=PONG") != std::string::npos, "Virtual UART RX->TX echo ('G' -> 'PONG') verified");
  CHECK((gpio_out & 0xFFu) == 0xA5u && ws0 == 0x123456u && ws1 == 0x654321u,
        "Virtual GPIO LED=0x%02X & WS2812=[0x%06X, 0x%06X] verified", gpio_out & 0xFFu, ws0, ws1);

  // Trigger 128 bursts x 4 beats (4 KiB = 512 words = 128 lines) of M3 External Write-DMA
  // into `0x4000_8000 .. 0x4000_8FFF` WHILE W1.5 CPU is actively reading & caching `sbuf[]`!
  const uint32_t seq_seed = 0x7700u;
  bfm.axil_write32(REG_DMA_CTRL, 0x2u);
  bfm.axil_write32(REG_DMA_BASE_LO, 0x40008000u);
  bfm.axil_write32(REG_DMA_BASE_HI, 0x00000000u);
  bfm.axil_write32(REG_DMA_BURST_CFG, (128u << 16) | (1u << 11) | (3u << 8) | 3u); // 128 x 4-beat INCR
  bfm.axil_write32(REG_DMA_STRIDE_GAP, (4u << 16) | 32u); // 32B stride, 4-cycle gap to race CPU refills!
  bfm.axil_write32(REG_DMA_SEED_LO, seq_seed);
  bfm.axil_write32(REG_DMA_SEED_HI, 0u);
  bfm.axil_write32(REG_DMA_CTRL, (1u << 16) | 0x1u); // GO!

  bool dma_done = false;
  for (int iter = 0; iter < 1000; ++iter) {
    bfm.tick(40);
    uint32_t dst = bfm.axil_read32(REG_DMA_CTRL);
    if ((dst & 0x3u) == 0x2u) { dma_done = true; break; }
  }
  uint32_t bursts_done = bfm.axil_read32(REG_DMA_BURSTS_DONE);
  uint32_t beats_done  = bfm.axil_read32(REG_DMA_BEATS_DONE);
  uint32_t snoop_delta = bfm.axil_read32(REG_DMA_SNOOP_DELTA);
  CHECK(dma_done && bursts_done == 128u && beats_done == 512u && snoop_delta == 128u,
        "M3 Write-DMA Injector completed 128 bursts / 512 beats with exact 128 hardware snoops (got %u)",
        snoop_delta);

  // Also use M3 injector (1-beat burst) to post mailbox `{seq_seed, 512, DONE}` to `0x4000_4010` & `0x4000_4000`
  // so the mailbox write ITSELF is hardware-snooped in L1D + Tile-L0!
  CHECK(bfm.axi_write_burst(0x40004010u, {uint64_t(seq_seed), 512ULL}) == 0, "Posted round_seq & nwords");
  // Snoop mailbox lines via 1-beat M3 DMA write of "DONE" (`0x444F4E45`) to `0x4000_4000`!
  bfm.axil_write32(REG_DMA_CTRL, 0x2u);
  bfm.axil_write32(REG_DMA_BASE_LO, 0x40004000u);
  bfm.axil_write32(REG_DMA_BURST_CFG, (1u << 16) | (1u << 11) | (3u << 8) | 0u); // 1 beat
  bfm.axil_write32(REG_DMA_SEED_LO, 0x444F4E45u ^ 0x40004000u);
  bfm.axil_write32(REG_DMA_SEED_HI, 0u);
  bfm.axil_write32(REG_DMA_CTRL, (1u << 16) | (1u << 2) | 0x1u); // mode 1: seed ^ pa == 0x444F4E45!

  bool saw_all_pass = false;
  for (int iter = 0; iter < 1500 && !saw_all_pass; ++iter) {
    bfm.tick(50);
    bfm.drain_vuart(uart_log);
    if (uart_log.find("[VCU1525_DIAG] ALL_PASS") != std::string::npos) saw_all_pass = true;
  }
  CHECK(saw_all_pass && uart_log.find("M3_SNOOP_STALE=0") != std::string::npos,
        "W1.5 CPU confirmed 0 stale words across all 512 cached words after M3 Write-DMA!");

  // --------------------------------------------------------------------------
  // Gate E: Mandatory SYSMONE4 >= 85.0 C Thermal Soft-Guard Trip & Recovery
  // --------------------------------------------------------------------------
  bfm.dut.sim_inject_en_i  = 1;
  bfm.dut.sim_temp_adc16_i = 0xB880; // ~86.9 C >= 85.0 C!
  bfm.tick(128);

  uint32_t st_trip = bfm.axil_read32(REG_DUT_STATUS);
  CHECK(bfm.dut.dut_clk_en_o == 0 && (st_trip & 0x1Bu) == 0x19u && (bfm.dut.usr_irq_o & 1u) == 1u,
        "Thermal spike (86.9 C >= 85.0 C) immediately gated BUFGCE clock, held DUT reset, set sticky trip & MSI");

  uint64_t cyc_t0 = bfm.read64_shadowed(REG_MCYCLE_LO);
  bfm.tick(200);
  uint64_t cyc_t1 = bfm.read64_shadowed(REG_MCYCLE_LO);
  CHECK(cyc_t0 == cyc_t1, "DUT mcycle frozen at %llu during thermal trip", (unsigned long long)cyc_t1);

  // Cool only partially to 78.0 C (0xB440 > 75.0 C hysteresis) & try to clear -> MUST stay tripped!
  bfm.dut.sim_temp_adc16_i = 0xB440;
  bfm.tick(128);
  bfm.axil_write32(REG_THERMAL_ACK_CFG, 0x54484D43u);
  bfm.tick(16);
  CHECK(((bfm.axil_read32(REG_THERMAL_STATUS) >> 18) & 1u) == 1u && bfm.dut.dut_clk_en_o == 0,
        "Thermal ack rejected at 78.0 C (> 75.0 C hysteresis) -- sticky protection remains engaged");

  // Cool safely to 32.0 C (0x9D00 <= 75.0 C) -> sticky MUST hold until explicit ack, then clear!
  bfm.dut.sim_temp_adc16_i = 0x9D00;
  bfm.tick(128);
  CHECK(((bfm.axil_read32(REG_THERMAL_STATUS) >> 18) & 1u) == 1u,
        "Sticky thermal trip remains latched after cooldown until host writes 'THMC' ack");

  bfm.axil_write32(REG_THERMAL_ACK_CFG, 0x54484D43u);
  bfm.tick(16);
  CHECK(((bfm.axil_read32(REG_THERMAL_STATUS) >> 18) & 1u) == 0u && bfm.dut.dut_clk_en_o == 1,
        "Thermal ack at 32.0 C cleanly cleared sticky trip and restored BUFGCE DUT clock!");

  return (g_fail == 0) ? 0 : 1;
}

static int run_w15_bench_suite(VcuHarnessBfm& bfm, const char* bench_bin) {
  std::printf("\n====================================================================\n");
  std::printf(" STAGE 1B: Full W1.5 v5.6 Bare+Sv39 CoreMark/Dhrystone on VCU1525\n");
  std::printf("====================================================================\n");

  bfm.reset_platform();
  CHECK(bfm.load_binary_file(bench_bin, 0x20000000u),
        "Preloaded W1.5 benchmark binary (%s) into Emulated XIP Flash", bench_bin);

  bfm.axil_write32(REG_MEM_LAT_CFG, (1u << 16) | (1u << 8) | 0u);
  bfm.axil_write32(REG_DUT_CTRL, 0x307u);
  bfm.tick(32);
  bfm.axil_write32(REG_DUT_CTRL, 0x006u); // release reset & run!

  std::string uart_log;
  bool done = false;
  for (uint64_t step = 0; step < 300000 && !done; ++step) {
    bfm.tick(100);
    bfm.drain_vuart(uart_log);
    size_t mpos = uart_log.find("[V55_BENCH_DONE]");
    if (mpos != std::string::npos && uart_log.find('\n', mpos) != std::string::npos) {
      done = true;
    }
  }
  bfm.tick(500);
  bfm.drain_vuart(uart_log);
  CHECK(done, "Reached [V55_BENCH_DONE] line over VCU1525 Virtual UART POP4");
  CHECK(uart_log.find("[V55_BENCH_DONE] pass=12 fail=0") != std::string::npos,
        "All 12/12 Bare + Sv39 Native/Thumb-2/Wasm CoreMark & Dhrystone runs PASSED on VCU1525 harness!");
  return (g_fail == 0) ? 0 : 1;
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* diag_bin  = nullptr;
  const char* bench_bin = nullptr;

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--diag") == 0 && i + 1 < argc) {
      diag_bin = argv[++i];
    } else if (std::strcmp(argv[i], "--bench") == 0 && i + 1 < argc) {
      bench_bin = argv[++i];
    }
  }

  if (!diag_bin && !bench_bin) {
    std::fprintf(stderr, "Usage: %s [--diag fw_vcu1525_diag.bin] [--bench fw_v55_sv39_bench.bin]\n", argv[0]);
    return 2;
  }

  VcuHarnessBfm bfm;
  int rc = 0;
  if (diag_bin)  rc |= run_diag_suite(bfm, diag_bin);
  if (bench_bin) rc |= run_w15_bench_suite(bfm, bench_bin);

  std::printf("\nSUMMARY [VCU1525_STAGE1_VERILATOR]: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (rc == 0 && g_fail == 0) ? 0 : 1;
}
