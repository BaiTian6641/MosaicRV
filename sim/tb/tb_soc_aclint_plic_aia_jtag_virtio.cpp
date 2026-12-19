// ============================================================================
// sim/tb/tb_soc_aclint_plic_aia_jtag_virtio.cpp
//
// Wave 21 Track 21-D End-to-End Verilator Verification Suite:
//   1. Multi-Hart ACLINT (1/2/4/6/8/16 harts + ASYNC_RTC=1 Gray-code CDC):
//      MSWI, MTIMER (mtime/mtimecmp), SSWI (setssip pulse & clear).
//   2. Multi-Hart PLIC (16 harts / 32 M+S contexts / 64 sources):
//      priority arbitration, lowest-ID tie-break, threshold masking, atomic
//      claim/complete, disabled-context complete rejection, level re-trigger.
//   3. AIA IMSIC (Smaia + Ssaia + GEILEN=4 Guest Files, 8 & 16 harts) &
//      APLIC Wired-IRQ-to-MSI Forwarding:
//      M/S/Guest seteipnum_le/be, hgeip zero-VM-Exit routing, vgein muxing,
//      xtopei priority & eithreshold, concurrent MSI+claim race safety,
//      APLIC Edge/Level/genmsi -> IMSIC MSI + Direct mode fallback.
//   4. IEEE 1149.1 JTAG TAP -> Async Toggle CDC DTM -> 16-Hart Debug Module:
//      IDCODE, BYPASS, DTMCS, DMI, synchronous multi-hart halt/resume groups
//      (hawindow/hasel), Abstract Access Register + progbuf postexec, Abstract
//      Access Memory, 64-bit System Bus Access (SBA), CDC busy overrun & recovery.
//   5. 16550A UART:
//      16-byte TX/RX FIFOs, DLAB/DLL/DLM/SCR, RX trigger levels, overrun RLS
//      vs RDA vs THRE prioritized IRQ, MCR internal loopback.
//   6. Modern VirtIO v2 MMIO Transport & Split-Virtqueue DMA Bridge:
//      Magic/Version/Features/Status handshake, QueueNotify -> avail/desc DMA
//      fetch -> host backend -> used.ring/used.idx DMA writeback -> IRQ/ACK.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_aclint_async.h"
#include "Vmosaic_aclint_h1.h"
#include "Vmosaic_aclint_h16.h"
#include "Vmosaic_aclint_h2.h"
#include "Vmosaic_aclint_h4.h"
#include "Vmosaic_aclint_h6.h"
#include "Vmosaic_aclint_h8.h"
#include "Vmosaic_aplic.h"
#include "Vmosaic_debug_dm.h"
#include "Vmosaic_imsic.h"
#include "Vmosaic_imsic_h16.h"
#include "Vmosaic_jtag_dtm.h"
#include "Vmosaic_plic.h"
#include "Vmosaic_uart16550.h"
#include "Vmosaic_virtio_mmio.h"

namespace {

int g_checks = 0;
int g_errors = 0;

void Check(bool ok, const std::string& msg) {
  ++g_checks;
  if (!ok) {
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
    ++g_errors;
  }
}

void CheckEq(uint64_t got, uint64_t exp, const std::string& msg) {
  ++g_checks;
  if (got != exp) {
    std::fprintf(stderr, "  [FAIL] %s: got 0x%llx, expected 0x%llx\n",
                 msg.c_str(), static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
    ++g_errors;
  }
}

// ============================================================================
// Suite 1: Parameterized Multi-Hart ACLINT (1, 2, 4, 6, 8, 16 harts + Async)
// ============================================================================

template <typename DutT, int NUM_HARTS>
void RunAclintSyncTest(const char* label) {
  DutT dut;
  dut.clk_i = 0;
  dut.rst_ni = 0;
  dut.rtc_tick_i = 0;
  dut.rtc_clk_i = 0;
  dut.rtc_rst_n_i = 0;
  dut.mmio_req_valid_i = 0;
  dut.mmio_req_we_i = 0;
  dut.mmio_req_addr_i = 0;
  dut.mmio_req_wstrb_i = 0;
  dut.mmio_req_wdata_i = 0;
  dut.mmio_rsp_ready_i = 1;
  dut.ssip_clr_i = 0;

  auto tick = [&]() {
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  };

  for (int i = 0; i < 4; ++i) tick();
  dut.rst_ni = 1;
  dut.rtc_rst_n_i = 1;
  tick();

  auto mmio_wr = [&](uint16_t addr, uint64_t data, uint8_t wstrb) -> bool {
    dut.mmio_req_valid_i = 1;
    dut.mmio_req_we_i = 1;
    dut.mmio_req_addr_i = addr;
    dut.mmio_req_wstrb_i = wstrb;
    dut.mmio_req_wdata_i = data;
    dut.mmio_rsp_ready_i = 1;
    tick();
    dut.mmio_req_valid_i = 0;
    dut.mmio_req_we_i = 0;
    Check(dut.mmio_rsp_valid_o == 1, std::string(label) + " write rsp_valid");
    return dut.mmio_rsp_err_o != 0;
  };

  auto mmio_rd = [&](uint16_t addr, uint64_t* out) -> bool {
    dut.mmio_req_valid_i = 1;
    dut.mmio_req_we_i = 0;
    dut.mmio_req_addr_i = addr;
    dut.mmio_req_wstrb_i = 0;
    dut.mmio_req_wdata_i = 0;
    dut.mmio_rsp_ready_i = 1;
    tick();
    dut.mmio_req_valid_i = 0;
    Check(dut.mmio_rsp_valid_o == 1, std::string(label) + " read rsp_valid");
    *out = dut.mmio_rsp_rdata_o;
    return dut.mmio_rsp_err_o != 0;
  };

  // Reset state: no MSIP, no MTIP (mtimecmp resets all-1s), no SSIP
  CheckEq(dut.irq_msip_o, 0, std::string(label) + " reset msip=0");
  CheckEq(dut.irq_mtip_o, 0, std::string(label) + " reset mtip=0");
  CheckEq(dut.irq_ssip_o, 0, std::string(label) + " reset ssip=0");
  CheckEq(dut.mtime_o, 0, std::string(label) + " reset mtime=0");

  // 1. MSWI: set and verify every hart individually (including odd +4 addresses)
  for (int h = 0; h < NUM_HARTS; ++h) {
    uint16_t addr = static_cast<uint16_t>(0x0000 + 4 * h);
    uint8_t strb = (addr & 4) ? 0xF0 : 0x0F;
    uint64_t wdat = (addr & 4) ? (1ull << 32) : 1ull;
    Check(!mmio_wr(addr, wdat, strb), std::string(label) + " msip write ok");
    CheckEq(dut.irq_msip_o, (1ull << h), std::string(label) + " msip exact hart set");
    uint64_t rd = 0;
    Check(!mmio_rd(addr, &rd), std::string(label) + " msip read ok");
    CheckEq(rd & 1ull, 1ull, std::string(label) + " msip readback=1");
    Check(!mmio_wr(addr, 0, strb), std::string(label) + " msip clear ok");
    CheckEq(dut.irq_msip_o, 0, std::string(label) + " msip cleared");
  }

  // 2. SSWI: write-1 sets 1-cycle pulse + sticky ssip, reads always 0, ssip_clr clears
  for (int h = 0; h < NUM_HARTS; ++h) {
    uint16_t addr = static_cast<uint16_t>(0xC000 + 4 * h);
    uint8_t strb = (addr & 4) ? 0xF0 : 0x0F;
    uint64_t wdat = (addr & 4) ? (1ull << 32) : 1ull;
    Check(!mmio_wr(addr, wdat, strb), std::string(label) + " setssip write ok");
    CheckEq(dut.irq_ssip_set_o, (1ull << h), std::string(label) + " setssip 1-cycle pulse");
    CheckEq(dut.irq_ssip_o, (1ull << h), std::string(label) + " ssip level set");
    tick();
    CheckEq(dut.irq_ssip_set_o, 0, std::string(label) + " setssip pulse auto-clears");
    uint64_t rd = 0xDEAD;
    Check(!mmio_rd(addr, &rd), std::string(label) + " setssip read ok");
    CheckEq(rd, 0, std::string(label) + " setssip read returns 0");
    dut.ssip_clr_i = static_cast<uint16_t>(1u << h);
    tick();
    dut.ssip_clr_i = 0;
    CheckEq(dut.irq_ssip_o, 0, std::string(label) + " ssip cleared by core handshake");
  }

  // 3. MTIMER: staggered mtimecmp[h] = 10 + 2*h, advance mtime via rtc_tick
  for (int h = 0; h < NUM_HARTS; ++h) {
    uint16_t addr = static_cast<uint16_t>(0x4000 + 8 * h);
    Check(!mmio_wr(addr, 10ull + 2ull * static_cast<uint64_t>(h), 0xFF),
          std::string(label) + " mtimecmp write ok");
  }
  dut.rtc_tick_i = 1;
  for (int step = 1; step <= 10 + 2 * NUM_HARTS; ++step) {
    tick();
    uint64_t exp_mask = 0;
    for (int h = 0; h < NUM_HARTS; ++h) {
      if (static_cast<uint64_t>(step) >= 10ull + 2ull * static_cast<uint64_t>(h)) {
        exp_mask |= (1ull << h);
      }
    }
    CheckEq(dut.mtime_o, static_cast<uint64_t>(step), std::string(label) + " mtime monotonic");
    CheckEq(dut.irq_mtip_o, exp_mask, std::string(label) + " mtip staggered match");
  }
  dut.rtc_tick_i = 0;

  // Raise mtimecmp for hart 0 above mtime -> clears mtip[0]
  Check(!mmio_wr(0x4000, 1000ull, 0xFF), std::string(label) + " raise mtimecmp0");
  CheckEq(dut.irq_mtip_o & 1ull, 0, std::string(label) + " mtip0 cleared");

  // Direct byte-strobed mtime write (low 32 bits)
  Check(!mmio_wr(0xBFF8, 0x00001234ull, 0x0F), std::string(label) + " mtime write low32");
  uint64_t mt_rd = 0;
  Check(!mmio_rd(0xBFF8, &mt_rd), std::string(label) + " mtime readback");
  CheckEq(mt_rd, 0x1234ull, std::string(label) + " mtime byte-strobed update");
}

void RunAclintAsyncCdcTest() {
  Vmosaic_aclint_async dut;
  dut.clk_i = 0;
  dut.rst_ni = 0;
  dut.rtc_tick_i = 0;
  dut.rtc_clk_i = 0;
  dut.rtc_rst_n_i = 0;
  dut.mmio_req_valid_i = 0;
  dut.mmio_req_we_i = 0;
  dut.mmio_req_addr_i = 0;
  dut.mmio_req_wstrb_i = 0;
  dut.mmio_req_wdata_i = 0;
  dut.mmio_rsp_ready_i = 1;
  dut.ssip_clr_i = 0;

  auto sys_tick = [&]() {
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  };
  auto rtc_tick = [&]() {
    dut.rtc_clk_i = 1;
    dut.eval();
    dut.rtc_clk_i = 0;
    dut.eval();
  };

  for (int i = 0; i < 4; ++i) {
    sys_tick();
    rtc_tick();
  }
  dut.rst_ni = 1;
  dut.rtc_rst_n_i = 1;

  uint64_t prev_mtime = 0;
  int rtc_edges = 0;
  for (int cyc = 0; cyc < 150; ++cyc) {
    if ((cyc % 3) == 0) {
      rtc_tick();
      ++rtc_edges;
    }
    sys_tick();
    uint64_t cur = dut.mtime_o;
    Check(cur >= prev_mtime, "ACLINT ASYNC_RTC Gray-CDC monotonic (no backward glitch)");
    Check(cur - prev_mtime <= 2, "ACLINT ASYNC_RTC Gray-CDC no corrupted multi-bit jump");
    prev_mtime = cur;
  }
  // Flush 2-stage synchronizer
  for (int i = 0; i < 4; ++i) sys_tick();
  CheckEq(dut.mtime_o, static_cast<uint64_t>(rtc_edges), "ACLINT ASYNC_RTC final synchronized count");

  // Software write to mtime in ASYNC_RTC mode adjusts offset cleanly
  dut.mmio_req_valid_i = 1;
  dut.mmio_req_we_i = 1;
  dut.mmio_req_addr_i = 0xBFF8;
  dut.mmio_req_wstrb_i = 0xFF;
  dut.mmio_req_wdata_i = 0x10000ull;
  sys_tick();
  dut.mmio_req_valid_i = 0;
  CheckEq(dut.mtime_o, 0x10000ull, "ACLINT ASYNC_RTC software mtime write offset");
  rtc_tick();
  rtc_tick();
  for (int i = 0; i < 4; ++i) sys_tick();
  CheckEq(dut.mtime_o, 0x10002ull, "ACLINT ASYNC_RTC continues counting after software write");
}

// ============================================================================
// Suite 2: Multi-Hart PLIC (16 Harts / 32 Contexts / 64 Sources)
// ============================================================================

void RunPlicTest() {
  Vmosaic_plic dut;
  dut.clk_i = 0;
  dut.rst_ni = 0;
  dut.irq_src_i = 0;
  dut.irq_edge_i = 0;
  dut.mmio_req_valid_i = 0;
  dut.mmio_req_we_i = 0;
  dut.mmio_req_addr_i = 0;
  dut.mmio_req_wdata_i = 0;
  dut.mmio_rsp_ready_i = 1;

  auto tick = [&]() {
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  };

  for (int i = 0; i < 4; ++i) tick();
  dut.rst_ni = 1;
  tick();

  auto wr = [&](uint32_t addr, uint32_t data) {
    dut.mmio_req_valid_i = 1;
    dut.mmio_req_we_i = 1;
    dut.mmio_req_addr_i = addr;
    dut.mmio_req_wdata_i = data;
    tick();
    dut.mmio_req_valid_i = 0;
    dut.mmio_req_we_i = 0;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 0, "PLIC MMIO write ok");
  };

  auto rd = [&](uint32_t addr) -> uint32_t {
    dut.mmio_req_valid_i = 1;
    dut.mmio_req_we_i = 0;
    dut.mmio_req_addr_i = addr;
    tick();
    dut.mmio_req_valid_i = 0;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 0, "PLIC MMIO read ok");
    return dut.mmio_rsp_rdata_o;
  };

  // Sources: 1 (prio 4), 7 (prio 5), 33 (prio 5), 64 (prio 7, edge-triggered)
  dut.irq_edge_i = (1ull << 63);  // bit 63 = source 64 is rising-edge
  wr(0x000000 + 4 * 1, 4);
  wr(0x000000 + 4 * 7, 5);
  wr(0x000000 + 4 * 33, 5);
  wr(0x000000 + 4 * 64, 7);

  // Context 0 (Hart 0 M-mode): enable sources 1, 7, 33, 64
  wr(0x002000 + 0x80 * 0 + 0, (1u << 1) | (1u << 7));
  wr(0x002000 + 0x80 * 0 + 4, (1u << (33 - 32)));
  wr(0x002000 + 0x80 * 0 + 8, (1u << (64 - 64)));
  // Context 31 (Hart 15 S-mode): enable sources 7, 33, 64; threshold = 4
  wr(0x002000 + 0x80 * 31 + 0, (1u << 7));
  wr(0x002000 + 0x80 * 31 + 4, (1u << (33 - 32)));
  wr(0x002000 + 0x80 * 31 + 8, (1u << (64 - 64)));
  wr(0x200000 + 0x1000 * 31 + 0, 4);  // thresh=4 -> allows prio >= 5

  // Context 2 (Hart 1 M-mode): threshold = 5 -> masks prio 5, allows prio 7
  wr(0x002000 + 0x80 * 2 + 0, (1u << 7));
  wr(0x002000 + 0x80 * 2 + 8, (1u << (64 - 64)));
  wr(0x200000 + 0x1000 * 2 + 0, 5);

  // Assert sources 1, 7, 33, 64 simultaneously
  dut.irq_src_i = (1ull << 0) | (1ull << 6) | (1ull << 32) | (1ull << 63);
  tick();

  Check((dut.irq_meip_o & (1u << 0)) != 0, "PLIC Hart 0 MEIP asserted");
  Check((dut.irq_meip_o & (1u << 1)) != 0, "PLIC Hart 1 MEIP asserted (prio 7 > thresh 5)");
  Check((dut.irq_seip_o & (1u << 15)) != 0, "PLIC Hart 15 SEIP asserted");

  // Pending bits check
  CheckEq(rd(0x001000), (1u << 1) | (1u << 7), "PLIC pending word 0");
  CheckEq(rd(0x001004), (1u << 1), "PLIC pending word 1 (src 33)");
  CheckEq(rd(0x001008), (1u << 0), "PLIC pending word 2 (src 64)");

  // Claim on Context 0 -> must return 64 (highest prio 7)
  CheckEq(rd(0x200000 + 0x1000 * 0 + 4), 64, "PLIC ctx 0 claims highest-prio src 64");
  // Now Context 1 (Hart 1 M, thresh=5) should drop MEIP because only prio<=5 remain!
  CheckEq((dut.irq_meip_o >> 1) & 1u, 0, "PLIC Hart 1 MEIP drops when prio 7 claimed (thresh 5 masks prio 5)");

  // Claim on Context 31 (Hart 15 S) -> tie between src 7 (prio 5) and src 33 (prio 5): lowest ID 7 MUST win!
  CheckEq(rd(0x200000 + 0x1000 * 31 + 4), 7, "PLIC ctx 31 tie-break returns lowest ID 7");
  // Next claim on Context 31 -> must return 33 (atomic claim prevented double-claim of 7!)
  CheckEq(rd(0x200000 + 0x1000 * 31 + 4), 33, "PLIC ctx 31 next claim returns src 33");
  // Hart 15 SEIP must now be 0 (src 1 not enabled for ctx 31)
  CheckEq((dut.irq_seip_o >> 15) & 1u, 0, "PLIC Hart 15 SEIP clears when all enabled pending claimed");

  // Complete src 7 from Context 4 (Hart 2 M, which does NOT have src 7 enabled) -> MUST BE IGNORED!
  wr(0x200000 + 0x1000 * 4 + 4, 7);
  tick();
  CheckEq((rd(0x001000) >> 7) & 1u, 0, "PLIC disabled-context complete ignored (src 7 stays inflight)");

  // Legal complete src 7 from Context 31 -> level-high src 7 re-pends on next cycle!
  wr(0x200000 + 0x1000 * 31 + 4, 7);
  tick();
  CheckEq((rd(0x001000) >> 7) & 1u, 1, "PLIC legal complete releases gateway; level-high src 7 re-pends");
  CheckEq((dut.irq_seip_o >> 15) & 1u, 1, "PLIC Hart 15 SEIP re-asserts on level re-pend");

  // Legal complete edge-triggered src 64 while input still high -> does NOT re-pend until new rising edge
  wr(0x200000 + 0x1000 * 0 + 4, 64);
  tick();
  CheckEq(rd(0x001008) & 1u, 0, "PLIC edge-triggered src 64 does not re-pend without new edge");
  dut.irq_src_i &= ~(1ull << 63);
  tick();
  dut.irq_src_i |= (1ull << 63);
  tick();
  CheckEq(rd(0x001008) & 1u, 1, "PLIC edge-triggered src 64 re-pends on fresh rising edge");
}

// ============================================================================
// Suite 3: AIA IMSIC (M/S/GEILEN=4 Guest Files) + APLIC Wired-to-MSI Engine
// ============================================================================

void RunAiaImsicAplicTest() {
  Vmosaic_aplic aplic;
  Vmosaic_imsic imsic;

  aplic.clk_i = 0; aplic.rst_ni = 0; aplic.irq_src_i = 0;
  aplic.mmio_req_valid_i = 0; aplic.mmio_req_we_i = 0;
  aplic.mmio_req_addr_i = 0; aplic.mmio_req_wdata_i = 0;
  aplic.mmio_rsp_ready_i = 1; aplic.msi_req_ready_i = 0;

  imsic.clk_i = 0; imsic.rst_ni = 0;
  imsic.mmio_req_valid_i = 0; imsic.mmio_req_we_i = 0;
  imsic.mmio_req_addr_i = 0; imsic.mmio_req_wdata_i = 0;
  imsic.mmio_rsp_ready_i = 1;
  imsic.csr_req_valid_i = 0; imsic.csr_req_op_i = 0;
  imsic.csr_req_hart_i = 0; imsic.csr_req_file_i = 0;
  imsic.csr_req_iselect_i = 0; imsic.csr_req_wdata_i = 0;
  imsic.topei_claim_valid_i = 0; imsic.topei_claim_hart_i = 0; imsic.topei_claim_file_i = 0;
  imsic.vgein_flat_i = 0;

  bool bridge_aplic_to_imsic = false;

  auto tick = [&]() {
    if (bridge_aplic_to_imsic) {
      aplic.eval();
      imsic.eval();
      imsic.mmio_req_valid_i = aplic.msi_req_valid_o;
      imsic.mmio_req_we_i    = aplic.msi_req_valid_o;
      imsic.mmio_req_addr_i  = aplic.msi_req_addr_o;
      imsic.mmio_req_wdata_i = aplic.msi_req_data_o;
      imsic.eval();
      aplic.msi_req_ready_i  = imsic.mmio_req_ready_o;
    }
    aplic.clk_i = 1; imsic.clk_i = 1;
    aplic.eval(); imsic.eval();
    aplic.clk_i = 0; imsic.clk_i = 0;
    aplic.eval(); imsic.eval();
  };

  for (int i = 0; i < 4; ++i) tick();
  aplic.rst_ni = 1;
  imsic.rst_ni = 1;
  tick();

  auto imsic_csr_wr = [&](uint32_t hart, uint32_t file, uint16_t isel, uint64_t val, uint8_t op = 1) {
    imsic.csr_req_valid_i = 1;
    imsic.csr_req_op_i = op;
    imsic.csr_req_hart_i = hart;
    imsic.csr_req_file_i = file;
    imsic.csr_req_iselect_i = isel;
    imsic.csr_req_wdata_i = val;
    imsic.eval();
    Check(imsic.csr_rsp_illegal_o == 0, "IMSIC indirect CSR legal");
    tick();
    imsic.csr_req_valid_i = 0;
    imsic.csr_req_op_i = 0;
  };

  auto imsic_csr_rd = [&](uint32_t hart, uint32_t file, uint16_t isel) -> uint64_t {
    imsic.csr_req_valid_i = 1;
    imsic.csr_req_op_i = 0;
    imsic.csr_req_hart_i = hart;
    imsic.csr_req_file_i = file;
    imsic.csr_req_iselect_i = isel;
    imsic.eval();
    uint64_t v = imsic.csr_rsp_rdata_o;
    imsic.csr_req_valid_i = 0;
    return v;
  };

  auto imsic_msi_wr = [&](uint32_t addr, uint32_t val) {
    imsic.mmio_req_valid_i = 1;
    imsic.mmio_req_we_i = 1;
    imsic.mmio_req_addr_i = addr;
    imsic.mmio_req_wdata_i = val;
    tick();
    imsic.mmio_req_valid_i = 0;
    imsic.mmio_req_we_i = 0;
    Check(imsic.mmio_rsp_valid_o == 1 && imsic.mmio_rsp_err_o == 0, "IMSIC MSI write ok");
  };

  auto imsic_claim = [&](uint32_t hart, uint32_t file) -> uint32_t {
    imsic.topei_claim_valid_i = 1;
    imsic.topei_claim_hart_i = hart;
    imsic.topei_claim_file_i = file;
    imsic.eval();
    uint32_t v = imsic.topei_claim_val_o;
    tick();
    imsic.topei_claim_valid_i = 0;
    return v;
  };

  // Enable eidelivery=1 and eie0=all-1s on all files of all 8 harts
  for (uint32_t h = 0; h < 8; ++h) {
    for (uint32_t f = 0; f < 6; ++f) {  // 0=M, 1=S, 2..5=Guest 1..4
      imsic_csr_wr(h, f, 0x070, 1ull);               // eidelivery = 1
      imsic_csr_wr(h, f, 0x0C0, 0xFFFF'FFFF'FFFF'FFFEull);  // eie0 = all enabled
    }
  }

  // 1. Direct MSI writes to Hart 2 Guest 2 (S/G group: 0x0100_0000 + (2*8 + 2)*0x1000 = 0x0101_2000)
  //    Send ID=25, ID=5 (LE), and ID=12 (BE -> byte-swapped 0x0C00_0000 at +0x004)
  uint32_t h2_g2_base = 0x01000000u + ((2u << 3) + 2u) * 0x1000u;
  imsic_msi_wr(h2_g2_base + 0x000, 25);
  imsic_msi_wr(h2_g2_base + 0x000, 5);
  imsic_msi_wr(h2_g2_base + 0x004, 0x0C000000u);  // BE for ID=12

  // Verify zero-VM-Exit Guest MSI delivery via hgeip and vgein routing
  // hgeip_flat_o bit index = h*4 + (g-1) = 2*4 + 1 = 9
  CheckEq((imsic.hgeip_flat_o >> 9) & 1u, 1, "IMSIC Hart 2 Guest 2 hgeip[2] asserted");
  CheckEq(imsic.irq_seip_o, 0, "IMSIC Guest MSI causes ZERO HS-mode SEIP");
  CheckEq(imsic.irq_meip_o, 0, "IMSIC Guest MSI causes ZERO M-mode MEIP");

  // Set Hart 2 vgein=1 (Guest 1) -> irq_vseip[2] must be 0
  imsic.vgein_flat_i = (1u << (2 * 3));
  imsic.eval();
  CheckEq((imsic.irq_vseip_o >> 2) & 1u, 0, "IMSIC vgein=1 does not see Guest 2 MSI");

  // Switch Hart 2 vgein=2 (Guest 2) -> irq_vseip[2]=1 and vstopei[2] reports lowest ID = 5!
  imsic.vgein_flat_i = (2u << (2 * 3));
  imsic.eval();
  CheckEq((imsic.irq_vseip_o >> 2) & 1u, 1, "IMSIC vgein=2 sees Guest 2 direct VSEIP");
  uint32_t h2_vstopei = imsic.vstopei_flat_o[2];
  CheckEq(h2_vstopei, (5u << 16) | 5u, "IMSIC vstopei selects highest-priority lowest ID 5");

  // 2. Concurrent MSI + Claim race on same (Hart 2, Guest 2, ID 5):
  //    Claim ID 5 while a fresh MSI for ID 5 arrives on the SAME cycle -> MUST NOT DROP NEW MSI!
  imsic.topei_claim_valid_i = 1;
  imsic.topei_claim_hart_i  = 2;
  imsic.topei_claim_file_i  = 3;  // file 3 = Guest 2 (0=M, 1=S, 2=G1, 3=G2)
  imsic.mmio_req_valid_i    = 1;
  imsic.mmio_req_we_i       = 1;
  imsic.mmio_req_addr_i     = h2_g2_base + 0x000;
  imsic.mmio_req_wdata_i    = 5;
  imsic.eval();
  CheckEq(imsic.topei_claim_val_o, (5u << 16) | 5u, "IMSIC race claim returns ID 5");
  tick();
  imsic.topei_claim_valid_i = 0;
  imsic.mmio_req_valid_i    = 0;
  imsic.mmio_req_we_i       = 0;
  CheckEq((imsic_csr_rd(2, 3, 0x080) >> 5) & 1ull, 1ull,
          "IMSIC concurrent MSI+claim preserves newly arrived MSI ID 5");

  // Now claim sequentially: 5 -> 12 -> 25 -> 0
  CheckEq(imsic_claim(2, 3), (5u << 16) | 5u, "IMSIC claim 1st = ID 5");
  // Test eithreshold = 15 (blocks ID 25, allows ID 12)
  imsic_csr_wr(2, 3, 0x072, 15ull);
  CheckEq(imsic_claim(2, 3), (12u << 16) | 12u, "IMSIC claim 2nd = ID 12 (< thresh 15)");
  CheckEq((imsic.hgeip_flat_o >> 9) & 1u, 0, "IMSIC ID 25 masked by eithreshold=15");
  imsic_csr_wr(2, 3, 0x072, 0ull);  // threshold 0 = allow all
  CheckEq((imsic.hgeip_flat_o >> 9) & 1u, 1, "IMSIC ID 25 unmasked when eithreshold=0");
  CheckEq(imsic_claim(2, 3), (25u << 16) | 25u, "IMSIC claim 3rd = ID 25");
  CheckEq(imsic_claim(2, 3), 0u, "IMSIC claim 4th = 0 (empty)");

  // 3. APLIC Wired-IRQ-to-MSI Forwarding into IMSIC!
  bridge_aplic_to_imsic = true;
  auto aplic_wr = [&](uint16_t addr, uint32_t data) {
    aplic.mmio_req_valid_i = 1;
    aplic.mmio_req_we_i = 1;
    aplic.mmio_req_addr_i = addr;
    aplic.mmio_req_wdata_i = data;
    tick();
    aplic.mmio_req_valid_i = 0;
    aplic.mmio_req_we_i = 0;
    Check(aplic.mmio_rsp_valid_o == 1 && aplic.mmio_rsp_err_o == 0, "APLIC write ok");
  };

  // domaincfg: IE=1 (bit 8), DM=1 MSI (bit 2)
  aplic_wr(0x0000, (1u << 8) | (1u << 2));
  // Source 1: Edge1 -> Hart 3 M-file (deleg=0, GuestIdx=0, EIID=11)
  aplic_wr(0x0004 + 4 * 0, 4u);  // SM_EDGE1=4
  aplic_wr(0x3004 + 4 * 0, (3u << 18) | 11u);
  aplic_wr(0x1EDC, 1);  // setienum = 1

  // Source 2: Level1 -> Hart 5 S-file (deleg=1, GuestIdx=0, EIID=22)
  aplic_wr(0x0004 + 4 * 1, (1u << 10) | 6u);  // D=1, SM_LEVEL1=6
  aplic_wr(0x3004 + 4 * 1, (5u << 18) | 22u);
  aplic_wr(0x1EDC, 2);

  // Source 3: Level1 -> Hart 7 Guest 3 (GuestIdx=3, EIID=9)
  aplic_wr(0x0004 + 4 * 2, 6u);  // SM_LEVEL1=6
  aplic_wr(0x3004 + 4 * 2, (7u << 18) | (3u << 12) | 9u);
  aplic_wr(0x1EDC, 3);

  // Fire wired IRQs 1, 2, 3 AND inject genmsi -> Hart 0 M-file EIID=4!
  aplic.irq_src_i = 0x7ull;
  aplic_wr(0x3000, (0u << 18) | 4u);  // genmsi: Hart 0, EIID 4
  for (int i = 0; i < 12; ++i) tick();

  imsic.vgein_flat_i = (3u << (7 * 3));
  imsic.eval();

  CheckEq((imsic.irq_meip_o >> 0) & 1u, 1, "APLIC genmsi -> IMSIC Hart 0 MEIP");
  CheckEq(imsic.mtopei_flat_o[0], (4u << 16) | 4u, "APLIC genmsi -> IMSIC Hart 0 mtopei=4");
  CheckEq((imsic.irq_meip_o >> 3) & 1u, 1, "APLIC Edge1 -> IMSIC Hart 3 MEIP");
  CheckEq(imsic.mtopei_flat_o[3], (11u << 16) | 11u, "APLIC Edge1 -> IMSIC Hart 3 mtopei=11");
  CheckEq((imsic.irq_seip_o >> 5) & 1u, 1, "APLIC Level1 -> IMSIC Hart 5 SEIP");
  CheckEq(imsic.stopei_flat_o[5], (22u << 16) | 22u, "APLIC Level1 -> IMSIC Hart 5 stopei=22");
  // Hart 7 Guest 3 = hgeip bit 7*4 + 2 = 30
  CheckEq((imsic.hgeip_flat_o >> 30) & 1u, 1, "APLIC Level1 -> IMSIC Hart 7 Guest 3 hgeip[3]");
  CheckEq((imsic.irq_vseip_o >> 7) & 1u, 1, "APLIC Level1 -> IMSIC Hart 7 direct VSEIP");
  CheckEq(imsic.vstopei_flat_o[7], (9u << 16) | 9u, "APLIC Level1 -> IMSIC Hart 7 vstopei=9");

  // Level no-flood check: claim Hart 5 S-file EIID 22 while src 2 stays high -> must NOT flood
  CheckEq(imsic_claim(5, 1), (22u << 16) | 22u, "IMSIC claim Hart 5 S-file EIID 22");
  for (int i = 0; i < 6; ++i) tick();
  CheckEq((imsic.irq_seip_o >> 5) & 1u, 0, "APLIC level-MSI no flood while line held high");
  // Drop and re-assert src 2 -> fresh MSI arrives!
  aplic.irq_src_i &= ~(1ull << 1);
  tick(); tick();
  aplic.irq_src_i |= (1ull << 1);
  for (int i = 0; i < 6; ++i) tick();
  CheckEq((imsic.irq_seip_o >> 5) & 1u, 1, "APLIC level-MSI re-fires after line drops and re-asserts");

  // Direct delivery mode fallback (DM=0)
  bridge_aplic_to_imsic = false;
  aplic_wr(0x0000, (1u << 8));  // IE=1, DM=0
  tick();
  CheckEq((aplic.direct_irq_o >> 5) & 1u, 1, "APLIC Direct Mode fallback drives direct_irq[5]");
  CheckEq((aplic.direct_irq_o >> 7) & 1u, 1, "APLIC Direct Mode fallback drives direct_irq[7]");

  // 4. Quick 16-hart IMSIC verification (Hart 15 Guest 4!)
  Vmosaic_imsic_h16 imsic16;
  imsic16.clk_i = 0; imsic16.rst_ni = 0;
  imsic16.mmio_req_valid_i = 0; imsic16.mmio_req_we_i = 0;
  imsic16.mmio_req_addr_i = 0; imsic16.mmio_req_wdata_i = 0;
  imsic16.mmio_rsp_ready_i = 1;
  imsic16.csr_req_valid_i = 0; imsic16.csr_req_op_i = 0;
  imsic16.csr_req_hart_i = 0; imsic16.csr_req_file_i = 0;
  imsic16.csr_req_iselect_i = 0; imsic16.csr_req_wdata_i = 0;
  imsic16.topei_claim_valid_i = 0; imsic16.topei_claim_hart_i = 0; imsic16.topei_claim_file_i = 0;
  imsic16.vgein_flat_i = 0;
  auto tick16 = [&]() {
    imsic16.clk_i = 1; imsic16.eval();
    imsic16.clk_i = 0; imsic16.eval();
  };
  for (int i = 0; i < 3; ++i) tick16();
  imsic16.rst_ni = 1; tick16();
  // Enable Hart 15 Guest 4 (file index 5)
  imsic16.csr_req_valid_i = 1; imsic16.csr_req_op_i = 1;
  imsic16.csr_req_hart_i = 15; imsic16.csr_req_file_i = 5;
  imsic16.csr_req_iselect_i = 0x070; imsic16.csr_req_wdata_i = 1; tick16();
  imsic16.csr_req_iselect_i = 0x0C0; imsic16.csr_req_wdata_i = 0xFFFFFFFFFFFFFFFEull; tick16();
  imsic16.csr_req_valid_i = 0;
  // Write MSI ID=42 to Hart 15 Guest 4: 0x0100_0000 + ((15<<3) + 4)*0x1000
  imsic16.mmio_req_valid_i = 1; imsic16.mmio_req_we_i = 1;
  imsic16.mmio_req_addr_i = 0x01000000u + ((15u << 3) + 4u) * 0x1000u;
  imsic16.mmio_req_wdata_i = 42; tick16();
  imsic16.mmio_req_valid_i = 0; imsic16.mmio_req_we_i = 0;
  imsic16.vgein_flat_i = (4ull << (15 * 3));
  imsic16.eval();
  CheckEq((imsic16.hgeip_flat_o >> 63) & 1ull, 1ull, "IMSIC-16H Hart 15 Guest 4 hgeip[63] asserted");
  CheckEq((imsic16.irq_vseip_o >> 15) & 1u, 1u, "IMSIC-16H Hart 15 direct VSEIP asserted");
  CheckEq(imsic16.vstopei_flat_o[15], (42u << 16) | 42u, "IMSIC-16H Hart 15 vstopei=42");
}

// ============================================================================
// Suite 4: IEEE 1149.1 JTAG TAP -> Async CDC DTM -> 16-Hart Debug Module
// ============================================================================

void RunJtagDtmDmTest() {
  Vmosaic_jtag_dtm dtm;
  Vmosaic_debug_dm dm;

  // Simulated 16-hart run state, GPR bank, and 64-bit SBA memory
  uint16_t harts_halted = 0;
  uint16_t harts_resumeack = 0;
  uint64_t hart_gprs[16][32];
  std::memset(hart_gprs, 0, sizeof(hart_gprs));
  std::map<uint64_t, uint64_t> sba_ram;
  int progbuf_exec_count[16] = {};

  dtm.tck_i = 0; dtm.trst_n_i = 0; dtm.tms_i = 1; dtm.tdi_i = 0;
  dtm.sys_clk_i = 0; dtm.sys_rst_n_i = 0;
  dtm.dmi_req_ready_i = 0; dtm.dmi_rsp_valid_i = 0;
  dtm.dmi_rsp_data_i = 0; dtm.dmi_rsp_op_i = 0;

  dm.clk_i = 0; dm.rst_ni = 0; dm.dmi_hardreset_i = 0;
  dm.dmi_req_valid_i = 0; dm.dmi_req_addr_i = 0; dm.dmi_req_data_i = 0; dm.dmi_req_op_i = 0;
  dm.dmi_rsp_ready_i = 0;
  dm.hart_halted_i = 0; dm.hart_running_i = 0xFFFF;
  dm.hart_unavail_i = 0; dm.hart_havereset_i = 0; dm.hart_resumeack_i = 0;
  dm.abs_reg_req_ready_i = 1; dm.abs_reg_rsp_valid_i = 0;
  dm.abs_reg_rsp_rdata_i = 0; dm.abs_reg_rsp_err_i = 0;
  dm.progbuf_exec_done_i = 0; dm.progbuf_exec_err_i = 0;
  dm.sba_req_ready_i = 1; dm.sba_rsp_valid_i = 0;
  dm.sba_rsp_rdata_i = 0; dm.sba_rsp_err_i = 0;

  bool pending_reg_rsp = false;
  uint64_t next_reg_rdata = 0;
  bool pending_sba_rsp = false;
  uint64_t next_sba_rdata = 0;

  auto wire_comb = [&]() {
    dtm.eval();
    dm.dmi_hardreset_i = dtm.dmi_hardreset_o;
    dm.dmi_req_valid_i = dtm.dmi_req_valid_o;
    dm.dmi_req_addr_i  = dtm.dmi_req_addr_o;
    dm.dmi_req_data_i  = dtm.dmi_req_data_o;
    dm.dmi_req_op_i    = dtm.dmi_req_op_o;
    dm.dmi_rsp_ready_i = dtm.dmi_rsp_ready_o;
    dm.eval();
    dtm.dmi_req_ready_i = dm.dmi_req_ready_o;
    dtm.dmi_rsp_valid_i = dm.dmi_rsp_valid_o;
    dtm.dmi_rsp_data_i  = dm.dmi_rsp_data_o;
    dtm.dmi_rsp_op_i    = dm.dmi_rsp_op_o;
    dtm.eval();
  };

  auto sys_tick = [&]() {
    wire_comb();
    // Service abstract register request
    bool take_reg = (dm.abs_reg_req_valid_o && dm.abs_reg_req_ready_i);
    uint64_t reg_rd = 0;
    if (take_reg) {
      uint32_t h = dm.abs_reg_hart_o;
      uint32_t r = dm.abs_reg_addr_o;
      if (r >= 0x1000 && r < 0x1020) {
        if (dm.abs_reg_write_o) {
          hart_gprs[h][r - 0x1000] = dm.abs_reg_wdata_o;
        } else {
          reg_rd = hart_gprs[h][r - 0x1000];
        }
      }
    }
    // Service progbuf execution
    uint16_t pb_done = dm.progbuf_exec_req_o;
    for (int h = 0; h < 16; ++h) {
      if ((pb_done >> h) & 1u) ++progbuf_exec_count[h];
    }
    dm.progbuf_exec_done_i = pb_done;

    // Service SBA / Abstract-Mem request
    bool take_sba = (dm.sba_req_valid_o && dm.sba_req_ready_i);
    uint64_t sba_rd = 0;
    if (take_sba) {
      uint64_t aligned = dm.sba_req_addr_o & ~7ull;
      if (dm.sba_req_we_o) {
        uint64_t cur = sba_ram[aligned];
        uint64_t wdat = dm.sba_req_wdata_o;
        uint8_t strb = dm.sba_req_wstrb_o;
        for (int b = 0; b < 8; ++b) {
          if ((strb >> b) & 1u) {
            cur = (cur & ~(0xFFull << (b * 8))) | (wdat & (0xFFull << (b * 8)));
          }
        }
        sba_ram[aligned] = cur;
      } else {
        sba_rd = sba_ram[aligned];
      }
    }

    // Update mock hart halt/resume response
    harts_halted |= dm.hart_haltreq_o;
    uint16_t resuming = dm.hart_resumereq_o & harts_halted;
    harts_halted &= ~resuming;
    harts_resumeack = resuming;
    dm.hart_halted_i    = harts_halted;
    dm.hart_running_i   = static_cast<uint16_t>(~harts_halted);
    dm.hart_resumeack_i = harts_resumeack;

    // Drive responses registered from previous cycle
    dm.abs_reg_rsp_valid_i = pending_reg_rsp ? 1 : 0;
    dm.abs_reg_rsp_rdata_i = next_reg_rdata;
    dm.sba_rsp_valid_i     = pending_sba_rsp ? 1 : 0;
    dm.sba_rsp_rdata_i     = next_sba_rdata;
    wire_comb();

    // Clock BOTH models simultaneously before propagating updated outputs
    dtm.sys_clk_i = 1; dm.clk_i = 1;
    dtm.eval(); dm.eval();
    wire_comb();
    dtm.sys_clk_i = 0; dm.clk_i = 0;
    dtm.eval(); dm.eval();
    wire_comb();

    pending_reg_rsp = take_reg;
    next_reg_rdata  = reg_rd;
    pending_sba_rsp = take_sba;
    next_sba_rdata  = sba_rd;
  };

  // Async TCK step: run `sys_per_tck` system clocks per TCK cycle (realistic async ratio!)
  int sys_per_tck = 5;
  auto jtag_step = [&](bool tms, bool tdi) -> bool {
    dtm.tms_i = tms ? 1 : 0;
    dtm.tdi_i = tdi ? 1 : 0;
    // Sample TDO before rising edge (driven on previous negedge per IEEE 1149.1)
    bool tdo_sample = (dtm.tdo_o != 0);
    dtm.tck_i = 1;
    wire_comb();
    for (int i = 0; i < sys_per_tck / 2; ++i) sys_tick();
    dtm.tck_i = 0;
    wire_comb();
    for (int i = 0; i < (sys_per_tck - sys_per_tck / 2); ++i) sys_tick();
    return tdo_sample;
  };

  // Reset both domains
  for (int i = 0; i < 4; ++i) {
    sys_tick();
    jtag_step(true, false);
  }
  dtm.trst_n_i = 1;
  dtm.sys_rst_n_i = 1;
  dm.rst_ni = 1;
  // Go to RTI (5x TMS=1 -> TLR, then TMS=0 -> RTI)
  for (int i = 0; i < 5; ++i) jtag_step(true, false);
  jtag_step(false, false);

  auto shift_ir = [&](uint8_t ir5) -> uint8_t {
    // From RTI: SEL_DR(1) -> SEL_IR(1) -> CAP_IR(0) -> SHIFT_IR(0)
    jtag_step(true, false);
    jtag_step(true, false);
    jtag_step(false, false);
    jtag_step(false, false);
    uint8_t out = 0;
    for (int b = 0; b < 5; ++b) {
      bool last = (b == 4);
      bool tdo = jtag_step(last, (ir5 >> b) & 1u);
      if (tdo) out |= static_cast<uint8_t>(1u << b);
    }
    // EXIT1_IR -> UPDATE_IR(1) -> RTI(0)
    jtag_step(true, false);
    jtag_step(false, false);
    return out;
  };

  auto shift_dr = [&](uint64_t val, int bits, int idle_cycles = 6) -> uint64_t {
    // From RTI: SEL_DR(1) -> CAP_DR(0) -> SHIFT_DR(0)
    jtag_step(true, false);
    jtag_step(false, false);
    jtag_step(false, false);
    uint64_t out = 0;
    for (int b = 0; b < bits; ++b) {
      bool last = (b == bits - 1);
      bool tdo = jtag_step(last, (val >> b) & 1ull);
      if (tdo) out |= (1ull << b);
    }
    // EXIT1_DR -> UPDATE_DR(1) -> RTI(0)
    jtag_step(true, false);
    jtag_step(false, false);
    for (int i = 0; i < idle_cycles; ++i) jtag_step(false, false);
    return out;
  };

  // 1. Check IDCODE immediately after TLR
  uint64_t idcode = shift_dr(0, 32, 1);
  CheckEq(idcode, 0x10001F01ull, "JTAG IDCODE shifts out 0x10001F01");

  // 2. Check BYPASS (IR=0x1F)
  uint8_t cap_ir = shift_ir(0x1F);
  CheckEq(cap_ir & 0x3, 0x1, "JTAG CAPTURE-IR LSBs == 2'b01 per IEEE 1149.1");
  uint64_t byp = shift_dr(0x5A, 9, 1);
  CheckEq((byp >> 1) & 0xFF, 0x5A, "JTAG BYPASS 1-bit delay register");

  // 3. Check DTMCS (IR=0x10)
  shift_ir(0x10);
  uint64_t dtmcs = shift_dr(0, 32, 1);
  CheckEq(dtmcs & 0xF, 1, "DTMCS version == 1");
  CheckEq((dtmcs >> 4) & 0x3F, 7, "DTMCS abits == 7");
  CheckEq((dtmcs >> 10) & 0x3, 0, "DTMCS dmistat == 0");

  // 4. DMI Access helper (41-bit DR: {addr[6:0], data[31:0], op[1:0]})
  shift_ir(0x11);
  auto dmi_op = [&](uint8_t addr, uint32_t data, uint8_t op, uint8_t* rsp_op_out = nullptr) -> uint32_t {
    uint64_t req = (static_cast<uint64_t>(addr & 0x7F) << 34) |
                   (static_cast<uint64_t>(data) << 2) | (op & 0x3);
    shift_dr(req, 41, 6);
    uint64_t rsp = shift_dr(0, 41, 2);  // NOP readback of result
    if (rsp_op_out) *rsp_op_out = static_cast<uint8_t>(rsp & 0x3);
    return static_cast<uint32_t>((rsp >> 2) & 0xFFFFFFFFull);
  };

  uint8_t rop = 0xFF;
  // Activate DM (dmcontrol = 0x10, dmactive = 1)
  dmi_op(0x10, 0x00000001u, 2, &rop);
  CheckEq(rop, 0, "DMI write dmcontrol.dmactive=1 OK");

  uint32_t dmstatus = dmi_op(0x11, 0, 1, &rop);
  CheckEq(rop, 0, "DMI read dmstatus OK");
  CheckEq(dmstatus & 0xF, 2, "DM version == 2 (0.13.2)");
  CheckEq((dmstatus >> 7) & 1u, 1, "DM authenticated == 1");
  CheckEq((dmstatus >> 11) & 1u, 1, "DM allrunning == 1 initially");

  uint32_t hartinfo = dmi_op(0x12, 0, 1, &rop);
  CheckEq(hartinfo & 0xFFF, 0x380, "DM hartinfo.dataaddr == 0x380");

  // 5. Synchronous Multi-Hart Halt Group (harts 0, 2, 4, 6, 15 = 0x8055)
  dmi_op(0x15, 0x00008055u, 2, &rop);  // hawindow = 0x8055
  // dmcontrol: haltreq(31)=1, hasel(26)=1, hartsello=0, dmactive(0)=1
  dmi_op(0x10, (1u << 31) | (1u << 26) | 1u, 2, &rop);
  CheckEq(harts_halted, 0x8055u, "DM synchronous halt group halted exact 5 harts (0x8055)");
  dmstatus = dmi_op(0x11, 0, 1, &rop);
  CheckEq((dmstatus >> 9) & 1u, 1, "DM dmstatus.allhalted == 1 for halt group");
  uint32_t haltsum0 = dmi_op(0x40, 0, 1, &rop);
  CheckEq(haltsum0, 0x8055u, "DM haltsum0 == 0x8055");

  // 6. Abstract Command: Access Register (64-bit write & read on halted Hart 6 + progbuf postexec!)
  dmi_op(0x10, (1u << 31) | (6u << 16) | 1u, 2, &rop);  // select hart 6, keep haltreq
  dmi_op(0x20, 0x00100073u, 2, &rop);                    // progbuf0 = ebreak
  dmi_op(0x04, 0xCAFEBABEu, 2, &rop);                    // data0
  dmi_op(0x05, 0xDEADBEEFu, 2, &rop);                    // data1
  // command: cmdtype=0, aarsize=3 (64b), transfer=1, write=1, regno=0x100A (x10)
  dmi_op(0x17, (3u << 20) | (1u << 17) | (1u << 16) | 0x100Au, 2, &rop);
  uint32_t abs_cs = dmi_op(0x16, 0, 1, &rop);
  CheckEq((abs_cs >> 8) & 0x7, 0, "DM Abstract GPR write cmderr == 0");
  CheckEq(hart_gprs[6][10], 0xDEADBEEFCAFEBABEull, "DM Abstract 64-bit GPR write landed in Hart 6 x10");

  // Read back x10 with postexec=1
  dmi_op(0x04, 0, 2, &rop);
  dmi_op(0x05, 0, 2, &rop);
  dmi_op(0x17, (3u << 20) | (1u << 18) | (1u << 17) | 0x100Au, 2, &rop);
  uint32_t d0 = dmi_op(0x04, 0, 1, &rop);
  uint32_t d1 = dmi_op(0x05, 0, 1, &rop);
  CheckEq((static_cast<uint64_t>(d1) << 32) | d0, 0xDEADBEEFCAFEBABEull,
          "DM Abstract 64-bit GPR readback matches");
  CheckEq(progbuf_exec_count[6], 1, "DM postexec executed progbuf on Hart 6");

  // 7. Abstract Command: Access Memory (64-bit write & read)
  dmi_op(0x06, 0x80001000u, 2, &rop);  // data2 = addr lo
  dmi_op(0x07, 0x00000000u, 2, &rop);  // data3 = addr hi
  dmi_op(0x04, 0x11223344u, 2, &rop);
  dmi_op(0x05, 0x55667788u, 2, &rop);
  // cmdtype=2 (AccessMem), aamsize=3 (64b), write=1
  dmi_op(0x17, (2u << 24) | (3u << 20) | (1u << 16), 2, &rop);
  CheckEq(sba_ram[0x80001000ull], 0x5566778811223344ull, "DM Abstract Access Memory 64b write");

  // 8. System Bus Access (SBA): 64-bit write + autoinc + sbreadonaddr readback
  // sbcs: sbreadonaddr(20)=0, sbaccess(19:17)=3 (64b), sbautoincrement(16)=1
  dmi_op(0x38, (3u << 17) | (1u << 16), 2, &rop);
  dmi_op(0x3A, 0x00000000u, 2, &rop);  // sbaddress1
  dmi_op(0x39, 0x80002000u, 2, &rop);  // sbaddress0
  dmi_op(0x3D, 0xA5A5A5A5u, 2, &rop);  // sbdata1
  dmi_op(0x3C, 0x12345678u, 2, &rop);  // sbdata0 -> triggers 64b SBA write + autoinc to 0x80002008!
  dmi_op(0x3D, 0xF00DCAFEu, 2, &rop);
  dmi_op(0x3C, 0x87654321u, 2, &rop);  // triggers 64b SBA write to 0x80002008!
  CheckEq(sba_ram[0x80002000ull], 0xA5A5A5A512345678ull, "DM SBA 64b write #1");
  CheckEq(sba_ram[0x80002008ull], 0xF00DCAFE87654321ull, "DM SBA 64b autoinc write #2");

  // Enable sbreadonaddr=1 and read back 0x80002000
  dmi_op(0x38, (1u << 20) | (3u << 17) | (1u << 16), 2, &rop);
  dmi_op(0x39, 0x80002000u, 2, &rop);  // triggers SBA read!
  uint32_t sbd0 = dmi_op(0x3C, 0, 1, &rop);
  uint32_t sbd1 = dmi_op(0x3D, 0, 1, &rop);
  CheckEq((static_cast<uint64_t>(sbd1) << 32) | sbd0, 0xA5A5A5A512345678ull,
          "DM SBA sbreadonaddr 64b readback");

  // 9. CDC Busy Overrun Safety Test: stall sys_clk (sys_per_tck = 0) so first DMI stays in flight!
  sys_per_tck = 0;
  uint64_t req_a = (static_cast<uint64_t>(0x04) << 34) | (0xABCD1234ull << 2) | 2ull;
  shift_dr(req_a, 41, 0);  // Launched into CDC, sys_clk has NOT ticked yet!
  Check(dtm.dtm_busy_tck_o == 1, "JTAG DTM reports CDC busy while request in flight");
  // Attempt second DMI scan while busy -> must return BUSY (3) and latch sticky dmistat=3!
  uint64_t req_b = (static_cast<uint64_t>(0x04) << 34) | (0x99999999ull << 2) | 2ull;
  uint64_t cap_busy = shift_dr(req_b, 41, 0);
  CheckEq(cap_busy & 0x3, 3, "JTAG DTM premature DMI returns op=3 (BUSY)");
  CheckEq(dtm.dtm_dmistat_tck_o, 3, "JTAG DTM sticky dmistat == 3");

  // Resume sys_clk and verify FIRST request (0xABCD1234) completed intact without corruption!
  sys_per_tck = 5;
  for (int i = 0; i < 10; ++i) jtag_step(false, false);
  // Clear sticky dmistat via DTMCS.dmireset (bit 16)
  shift_ir(0x10);
  shift_dr(1ull << 16, 32, 2);
  CheckEq(dtm.dtm_dmistat_tck_o, 0, "DTMCS.dmireset clears sticky dmistat");
  shift_ir(0x11);
  CheckEq(dmi_op(0x04, 0, 1, &rop), 0xABCD1234u,
          "JTAG CDC overrun preserved in-flight first request payload intact");

  // 10. Synchronous Multi-Hart Resume Group
  // dmcontrol: haltreq=0, resumereq(30)=1, hasel(26)=1, hartsello=0, dmactive=1
  dmi_op(0x10, (1u << 30) | (1u << 26) | 1u, 2, &rop);
  CheckEq(harts_halted, 0, "DM synchronous resume group resumed all 5 harts");
  dmstatus = dmi_op(0x11, 0, 1, &rop);
  CheckEq((dmstatus >> 17) & 1u, 1, "DM dmstatus.allresumeack == 1");
  CheckEq((dmstatus >> 11) & 1u, 1, "DM dmstatus.allrunning == 1");
}

// ============================================================================
// Suite 5: 16550A UART (16-Byte TX/RX FIFOs, Loopback, Prioritized IRQ)
// ============================================================================

void RunUart16550Test() {
  Vmosaic_uart16550 dut;
  dut.clk_i = 0; dut.rst_ni = 0;
  dut.mmio_req_valid_i = 0; dut.mmio_req_we_i = 0;
  dut.mmio_req_addr_i = 0; dut.mmio_req_wdata_i = 0;
  dut.mmio_rsp_ready_i = 1;
  dut.tx_ready_i = 0; dut.rx_valid_i = 0; dut.rx_data_i = 0;

  auto tick = [&]() {
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  };
  for (int i = 0; i < 4; ++i) tick();
  dut.rst_ni = 1; tick();

  auto wr = [&](uint8_t reg, uint8_t val) {
    dut.mmio_req_valid_i = 1; dut.mmio_req_we_i = 1;
    dut.mmio_req_addr_i = static_cast<uint8_t>(reg << 2);
    dut.mmio_req_wdata_i = val;
    tick();
    dut.mmio_req_valid_i = 0; dut.mmio_req_we_i = 0;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 0, "UART16550 write ok");
  };
  auto rd = [&](uint8_t reg) -> uint8_t {
    dut.mmio_req_valid_i = 1; dut.mmio_req_we_i = 0;
    dut.mmio_req_addr_i = static_cast<uint8_t>(reg << 2);
    tick();
    dut.mmio_req_valid_i = 0;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 0, "UART16550 read ok");
    return static_cast<uint8_t>(dut.mmio_rsp_rdata_o & 0xFF);
  };

  // 1. DLAB baud divisor & SCR scratchpad
  wr(3, 0x83);  // LCR: DLAB=1, 8N1
  wr(0, 0x36);  // DLL
  wr(1, 0x01);  // DLM
  CheckEq(rd(0), 0x36, "UART16550 DLL readback");
  CheckEq(rd(1), 0x01, "UART16550 DLM readback");
  wr(3, 0x03);  // LCR: DLAB=0, 8N1
  wr(7, 0xA5);  // SCR
  CheckEq(rd(7), 0xA5, "UART16550 SCR readback");

  // 2. Enable 16-byte FIFOs (FCR = 0x47: trig=4, tx/rx reset, fifo_en=1)
  wr(2, 0x47);
  CheckEq(rd(2) & 0xC0, 0xC0, "UART16550 IIR[7:6] == 2'b11 confirms 16550A FIFO mode");

  // 3. Fill 16-byte TX FIFO while host stalled, enable ETBEI, then drain via host stream
  wr(1, 0x07);  // IER: ELSI | ETBEI | ERBFI
  CheckEq(dut.irq_o, 1, "UART16550 THRE IRQ asserted when TX empty & ETBEI enabled");
  for (int i = 0; i < 16; ++i) {
    wr(0, static_cast<uint8_t>('A' + i));
  }
  CheckEq(dut.tx_fifo_level_o, 16, "UART16550 TX FIFO filled to 16 bytes");
  CheckEq((rd(5) >> 5) & 1u, 0, "UART16550 LSR.THRE == 0 while TX non-empty");
  CheckEq(dut.irq_o, 0, "UART16550 THRE IRQ cleared after THR write");

  std::string tx_str;
  dut.tx_ready_i = 1;
  for (int i = 0; i < 16; ++i) {
    Check(dut.tx_valid_o == 1, "UART16550 host tx_valid asserted");
    tx_str.push_back(static_cast<char>(dut.tx_data_o));
    tick();
  }
  dut.tx_ready_i = 0;
  Check(tx_str == "ABCDEFGHIJKLMNOP", "UART16550 16-byte TX FIFO exact stream order");
  CheckEq(dut.tx_fifo_level_o, 0, "UART16550 TX FIFO empty after drain");
  CheckEq(dut.irq_o, 1, "UART16550 THRE IRQ fires on TX FIFO empty");
  CheckEq(rd(2) & 0x0F, 0x02, "UART16550 IIR reports THRE (0x02)");
  CheckEq(dut.irq_o, 0, "UART16550 IIR read acknowledges THRE IRQ");

  // 4. Push 17 RX bytes -> verify trigger=4 RDA IRQ, then overrun RLS IRQ priority!
  for (int i = 0; i < 17; ++i) {
    dut.rx_valid_i = 1;
    dut.rx_data_i = static_cast<uint8_t>('a' + i);
    tick();
  }
  dut.rx_valid_i = 0;
  CheckEq(dut.rx_fifo_level_o, 16, "UART16550 RX FIFO capped at 16 bytes");
  CheckEq(dut.irq_o, 1, "UART16550 IRQ asserted on RX data + overrun");
  CheckEq(rd(2) & 0x0F, 0x06, "UART16550 RLS overrun (0x06) preempts RDA (0x04)");
  uint8_t lsr = rd(5);  // Clears OE!
  CheckEq(lsr & 0x03, 0x03, "UART16550 LSR reports DR|OE");
  CheckEq(rd(2) & 0x0F, 0x04, "UART16550 after LSR read, IIR falls through to RDA (0x04)");

  std::string rx_str;
  for (int i = 0; i < 16; ++i) {
    rx_str.push_back(static_cast<char>(rd(0)));
  }
  Check(rx_str == "abcdefghijklmnop", "UART16550 16-byte RX FIFO exact stream order");
  CheckEq(dut.irq_o, 0, "UART16550 IRQ deasserts after draining RX FIFO");

  // 5. Internal MCR loopback (MCR[4]=1)
  wr(4, 0x10);
  const char* msg = "MOSAIC";
  for (int i = 0; i < 6; ++i) wr(0, static_cast<uint8_t>(msg[i]));
  for (int i = 0; i < 8; ++i) tick();
  std::string lb;
  for (int i = 0; i < 6; ++i) lb.push_back(static_cast<char>(rd(0)));
  Check(lb == "MOSAIC", "UART16550 MCR internal loopback round-trip");
}

// ============================================================================
// Suite 6: Modern VirtIO v2 MMIO Transport & Split-Virtqueue DMA Bridge
// ============================================================================

void RunVirtioMmioTest() {
  Vmosaic_virtio_mmio dut;
  dut.clk_i = 0; dut.rst_ni = 0;
  dut.dev_features_ext_i = (1ull << 6);  // VIRTIO_BLK_F_BLK_SIZE
  dut.cfg_irq_pulse_i = 0;
  dut.cfg_wr_en_i = 0; dut.cfg_wr_idx_i = 0; dut.cfg_wr_data_i = 0;
  dut.mmio_req_valid_i = 0; dut.mmio_req_we_i = 0;
  dut.mmio_req_addr_i = 0; dut.mmio_req_wdata_i = 0; dut.mmio_req_wstrb_i = 0xFu;
  dut.mmio_rsp_ready_i = 1;
  dut.dma_req_ready_i = 1; dut.dma_rsp_valid_i = 0;
  dut.dma_rsp_rdata_i = 0; dut.dma_rsp_err_i = 0;
  dut.desc_ready_i = 0;
  dut.used_valid_i = 0; dut.used_queue_i = 0; dut.used_id_i = 0; dut.used_len_i = 0;

  // Simulated guest physical RAM (64-bit aligned words)
  std::map<uint64_t, uint64_t> ram;
  auto ram_write16 = [&](uint64_t addr, uint16_t val) {
    uint64_t al = addr & ~7ull;
    unsigned shift = static_cast<unsigned>((addr & 7ull) * 8);
    uint64_t cur = ram[al];
    cur = (cur & ~(0xFFFFull << shift)) | (static_cast<uint64_t>(val) << shift);
    ram[al] = cur;
  };
  auto ram_read16 = [&](uint64_t addr) -> uint16_t {
    uint64_t al = addr & ~7ull;
    unsigned shift = static_cast<unsigned>((addr & 7ull) * 8);
    return static_cast<uint16_t>((ram[al] >> shift) & 0xFFFFull);
  };
  auto ram_read32 = [&](uint64_t addr) -> uint32_t {
    uint64_t al = addr & ~7ull;
    unsigned shift = static_cast<unsigned>((addr & 7ull) * 8);
    return static_cast<uint32_t>((ram[al] >> shift) & 0xFFFFFFFFull);
  };

  struct FetchedDesc {
    uint8_t q;
    uint16_t id;
    uint64_t addr;
    uint32_t len;
    uint16_t flags;
    uint16_t next;
  };
  std::vector<FetchedDesc> fetched;

  bool dma_rsp_pend = false;
  uint64_t dma_rsp_val = 0;

  auto tick = [&]() {
    dut.eval();
    bool take_dma = (dut.dma_req_valid_o && dut.dma_req_ready_i);
    uint64_t rval = 0;
    if (take_dma) {
      uint64_t al = dut.dma_req_addr_o & ~7ull;
      if (dut.dma_req_we_o) {
        uint64_t cur = ram[al];
        uint64_t wd = dut.dma_req_wdata_o;
        uint8_t st = dut.dma_req_wstrb_o;
        for (int b = 0; b < 8; ++b) {
          if ((st >> b) & 1u) {
            cur = (cur & ~(0xFFull << (b * 8))) | (wd & (0xFFull << (b * 8)));
          }
        }
        ram[al] = cur;
      } else {
        rval = ram[al];
      }
    }

    if (dut.desc_valid_o && dut.desc_ready_i) {
      fetched.push_back({static_cast<uint8_t>(dut.desc_queue_o), dut.desc_id_o,
                         dut.desc_addr_o, dut.desc_len_o, dut.desc_flags_o, dut.desc_next_o});
    }

    dut.dma_rsp_valid_i = dma_rsp_pend ? 1 : 0;
    dut.dma_rsp_rdata_i = dma_rsp_val;
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();

    dma_rsp_pend = take_dma;
    dma_rsp_val  = rval;
  };

  for (int i = 0; i < 4; ++i) tick();
  dut.rst_ni = 1; tick();

  // Preload VirtIO-blk capacity (1024 sectors) in config space word 0
  dut.cfg_wr_en_i = 1; dut.cfg_wr_idx_i = 0; dut.cfg_wr_data_i = 1024;
  tick();
  dut.cfg_wr_en_i = 0;

  auto wr = [&](uint16_t addr, uint32_t data, uint8_t wstrb = 0xFu) {
    dut.mmio_req_valid_i = 1; dut.mmio_req_we_i = 1;
    dut.mmio_req_addr_i = addr; dut.mmio_req_wdata_i = data; dut.mmio_req_wstrb_i = wstrb;
    tick();
    dut.mmio_req_valid_i = 0; dut.mmio_req_we_i = 0; dut.mmio_req_wstrb_i = 0xFu;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 0, "VirtIO MMIO write ok");
  };
  auto rd = [&](uint16_t addr) -> uint32_t {
    dut.mmio_req_valid_i = 1; dut.mmio_req_we_i = 0;
    dut.mmio_req_addr_i = addr;
    tick();
    dut.mmio_req_valid_i = 0;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 0, "VirtIO MMIO read ok");
    return dut.mmio_rsp_rdata_o;
  };

  // 1. Standard VirtIO v2 discovery
  CheckEq(rd(0x000), 0x74726976u, "VirtIO MagicValue == 'virt'");
  CheckEq(rd(0x004), 2u, "VirtIO Version == 2");
  CheckEq(rd(0x008), 2u, "VirtIO DeviceID == 2 (blk)");
  CheckEq(rd(0x00C), 0x4D535256u, "VirtIO VendorID == 'MSRV'");
  CheckEq(rd(0x100), 1024u, "VirtIO ConfigSpace[0] == 1024 sectors");

  // 2. Feature negotiation & Status sequence
  wr(0x070, 0);     // Reset
  wr(0x070, 1 | 2); // ACKNOWLEDGE | DRIVER
  wr(0x014, 0);
  CheckEq(rd(0x010), 1u << 6, "VirtIO DeviceFeatures[31:0]");
  wr(0x014, 1);
  CheckEq(rd(0x010), 1u, "VirtIO DeviceFeatures[63:32] has VIRTIO_F_VERSION_1");
  wr(0x024, 0); wr(0x020, 1u << 6);
  wr(0x024, 1); wr(0x020, 1u);
  wr(0x070, 1 | 2 | 8);  // + FEATURES_OK

  // 3. Configure Split Virtqueue 0 in guest RAM
  constexpr uint64_t kDescBase = 0x80100000ull;
  constexpr uint64_t kDrvBase  = 0x80101000ull;
  constexpr uint64_t kDevBase  = 0x80102000ull;

  wr(0x030, 0);  // QueueSel = 0
  CheckEq(rd(0x034), 64u, "VirtIO QueueNumMax == 64");
  wr(0x038, 16); // QueueNum = 16
  wr(0x080, static_cast<uint32_t>(kDescBase)); wr(0x084, static_cast<uint32_t>(kDescBase >> 32));
  wr(0x090, static_cast<uint32_t>(kDrvBase));  wr(0x094, static_cast<uint32_t>(kDrvBase >> 32));
  wr(0x0A0, static_cast<uint32_t>(kDevBase));  wr(0x0A4, static_cast<uint32_t>(kDevBase >> 32));
  wr(0x044, 1);  // QueueReady = 1
  CheckEq(rd(0x044), 1u, "VirtIO QueueReady readback == 1");
  wr(0x070, 1 | 2 | 8 | 4);  // + DRIVER_OK

  // Populate 2 descriptors in guest RAM: desc[3] and desc[7]
  ram[kDescBase + 3 * 16 + 0] = 0x80200000ull;
  ram[kDescBase + 3 * 16 + 8] = (4ull << 48) | (1ull << 32) | 512ull;  // next=4, flags=NEXT, len=512
  ram[kDescBase + 7 * 16 + 0] = 0x80201000ull;
  ram[kDescBase + 7 * 16 + 8] = (0ull << 48) | (2ull << 32) | 1024ull; // next=0, flags=WRITE, len=1024

  // Driver avail ring: flags=0, idx=2, ring[0]=3, ring[1]=7
  ram_write16(kDrvBase + 0, 0);
  ram_write16(kDrvBase + 2, 2);
  ram_write16(kDrvBase + 4, 3);
  ram_write16(kDrvBase + 6, 7);

  // Ring doorbell QueueNotify = 0 and accept descriptors on host backend
  dut.desc_ready_i = 1;
  wr(0x050, 0);
  for (int i = 0; i < 40 && fetched.size() < 2; ++i) tick();
  dut.desc_ready_i = 0;

  CheckEq(fetched.size(), 2, "VirtIO DMA fetched both split-virtqueue descriptors");
  if (fetched.size() == 2) {
    CheckEq(fetched[0].id, 3, "VirtIO desc #0 id == 3");
    CheckEq(fetched[0].addr, 0x80200000ull, "VirtIO desc #0 addr");
    CheckEq(fetched[0].len, 512u, "VirtIO desc #0 len");
    CheckEq(fetched[0].flags, 1u, "VirtIO desc #0 flags");
    CheckEq(fetched[0].next, 4u, "VirtIO desc #0 next");
    CheckEq(fetched[1].id, 7, "VirtIO desc #1 id == 7");
    CheckEq(fetched[1].addr, 0x80201000ull, "VirtIO desc #1 addr");
    CheckEq(fetched[1].len, 1024u, "VirtIO desc #1 len");
    CheckEq(fetched[1].flags, 2u, "VirtIO desc #1 flags");
  }

  // Host submits two used-buffer completions -> hardware writes used.ring + used.idx + raises IRQ!
  auto submit_used = [&](uint16_t id, uint32_t len) {
    dut.used_valid_i = 1; dut.used_queue_i = 0;
    dut.used_id_i = id; dut.used_len_i = len;
    for (int i = 0; i < 20; ++i) {
      dut.eval();
      bool accepted = (dut.used_ready_o != 0);
      tick();
      if (accepted) break;
    }
    dut.used_valid_i = 0;
    for (int i = 0; i < 20; ++i) tick();
  };

  submit_used(3, 512);
  submit_used(7, 1024);

  CheckEq(dut.dma_err_o, 0, "VirtIO DMA completed with zero errors");
  CheckEq(ram_read16(kDevBase + 2), 2, "VirtIO DMA updated used.idx == 2 in guest RAM");
  CheckEq(ram_read32(kDevBase + 4 + 0), 3, "VirtIO used.ring[0].id == 3");
  CheckEq(ram_read32(kDevBase + 4 + 4), 512, "VirtIO used.ring[0].len == 512");
  CheckEq(ram_read32(kDevBase + 4 + 8), 7, "VirtIO used.ring[1].id == 7");
  CheckEq(ram_read32(kDevBase + 4 + 12), 1024, "VirtIO used.ring[1].len == 1024");
  CheckEq(dut.irq_o, 1, "VirtIO Used Buffer Notification IRQ asserted");
  CheckEq(rd(0x060), 1u, "VirtIO InterruptStatus == 1");
  wr(0x064, 1u);  // InterruptACK
  CheckEq(rd(0x060), 0u, "VirtIO InterruptStatus cleared after InterruptACK");
  CheckEq(dut.irq_o, 0, "VirtIO IRQ deasserted after InterruptACK");

  // Config change notification
  dut.cfg_irq_pulse_i = 1;
  tick();
  dut.cfg_irq_pulse_i = 0;
  CheckEq(rd(0x0FC), 1u, "VirtIO ConfigGeneration incremented to 1");
  CheckEq(rd(0x060), 2u, "VirtIO InterruptStatus bit 1 (Config Change) asserted");
  wr(0x064, 2u);
  CheckEq(dut.irq_o, 0, "VirtIO Config Change IRQ cleared");

  // 4. OS-P1: VirtIO v1.2 section 4.2.2 sub-word (8-bit & 16-bit) config-space reads
  // Preload distinct byte pattern across config words 0 & 1 (0x100..0x107)
  const uint32_t kCfgW0 = 0xD3C2B1A0u;
  const uint32_t kCfgW1 = 0x17263544u;
  dut.cfg_wr_en_i = 1; dut.cfg_wr_idx_i = 0; dut.cfg_wr_data_i = kCfgW0; tick();
  dut.cfg_wr_en_i = 1; dut.cfg_wr_idx_i = 1; dut.cfg_wr_data_i = kCfgW1; tick();
  dut.cfg_wr_en_i = 0;

  // Verify exact lane-aligned 32-bit return + w4_cluster_top ({w,w}) & LSU (>> {addr[2:0], 3'b0}) extraction
  const uint8_t kExpBytes[8] = {0xA0, 0xB1, 0xC2, 0xD3, 0x44, 0x35, 0x26, 0x17};
  for (uint16_t off = 0; off < 8; ++off) {
    const uint16_t addr = 0x100u + off;
    const uint32_t raw_w = rd(addr);
    CheckEq(raw_w, (off < 4) ? kCfgW0 : kCfgW1, "VirtIO 8-bit cfg read returns lane-aligned word");
    const uint64_t bus64 = (static_cast<uint64_t>(raw_w) << 32) | static_cast<uint64_t>(raw_w);
    const uint8_t lsu_b = static_cast<uint8_t>((bus64 >> ((addr & 7u) * 8u)) & 0xFFu);
    CheckEq(lsu_b, kExpBytes[off], "VirtIO 8-bit cfg read LSU byte-lane extraction exact");
  }
  const uint16_t kExpHalfs[4] = {0xB1A0u, 0xD3C2u, 0x3544u, 0x1726u};
  for (uint16_t idx = 0; idx < 4; ++idx) {
    const uint16_t addr = 0x100u + idx * 2u;
    const uint32_t raw_w = rd(addr);
    const uint64_t bus64 = (static_cast<uint64_t>(raw_w) << 32) | static_cast<uint64_t>(raw_w);
    const uint16_t lsu_h = static_cast<uint16_t>((bus64 >> ((addr & 7u) * 8u)) & 0xFFFFu);
    CheckEq(lsu_h, kExpHalfs[idx], "VirtIO 16-bit cfg read LSU halfword-lane extraction exact");
  }

  // 5. SOC-P1-1: VirtIO v1.2 section 4.2.2 byte-strobed 8-bit & 16-bit config-space writes (0x100..0x107)
  // Verify each single-byte write at 0x100..0x107 updates ONLY its target byte lane and preserves all adjacent bytes!
  uint32_t exp_w0 = kCfgW0;
  uint32_t exp_w1 = kCfgW1;
  const uint8_t kPatchBytes[8] = {0x5A, 0x6B, 0x7C, 0x8D, 0x9E, 0xAF, 0xB0, 0xC1};
  for (uint16_t off = 0; off < 8; ++off) {
    const uint16_t addr = 0x100u + off;
    const unsigned lane = off & 3u;
    const uint8_t strb = static_cast<uint8_t>(1u << lane);
    // Drive distinct poison bytes in unenabled lanes to prove hardware strictly masks via mmio_req_wstrb_i!
    const uint32_t poison = 0x55555555u ^ (0xFFu << (lane * 8u));
    const uint32_t wdata = (poison & ~(0xFFu << (lane * 8u))) | (static_cast<uint32_t>(kPatchBytes[off]) << (lane * 8u));
    wr(addr, wdata, strb);
    if (off < 4) {
      exp_w0 = (exp_w0 & ~(0xFFu << (lane * 8u))) | (static_cast<uint32_t>(kPatchBytes[off]) << (lane * 8u));
    } else {
      exp_w1 = (exp_w1 & ~(0xFFu << (lane * 8u))) | (static_cast<uint32_t>(kPatchBytes[off]) << (lane * 8u));
    }
    CheckEq(rd(0x100), exp_w0, "VirtIO 8-bit cfg write preserves adjacent bytes in word 0");
    CheckEq(rd(0x104), exp_w1, "VirtIO 8-bit cfg write preserves adjacent bytes in word 1");
  }

  // Verify 16-bit halfword writes at 0x100, 0x102, 0x104, 0x106 preserve untouched halfwords!
  const uint16_t kPatchHalfs[4] = {0x1234u, 0x5678u, 0x9ABCu, 0xDEF0u};
  for (uint16_t idx = 0; idx < 4; ++idx) {
    const uint16_t addr = 0x100u + idx * 2u;
    const unsigned hi_half = idx & 1u;
    const uint8_t strb = hi_half ? 0xCu : 0x3u;
    const uint32_t shift = hi_half * 16u;
    const uint32_t wdata = (0xA5A5A5A5u & ~(0xFFFFu << shift)) | (static_cast<uint32_t>(kPatchHalfs[idx]) << shift);
    wr(addr, wdata, strb);
    if (idx < 2) {
      exp_w0 = (exp_w0 & ~(0xFFFFu << shift)) | (static_cast<uint32_t>(kPatchHalfs[idx]) << shift);
    } else {
      exp_w1 = (exp_w1 & ~(0xFFFFu << shift)) | (static_cast<uint32_t>(kPatchHalfs[idx]) << shift);
    }
    CheckEq(rd(0x100), exp_w0, "VirtIO 16-bit cfg write preserves adjacent halfword in word 0");
    CheckEq(rd(0x104), exp_w1, "VirtIO 16-bit cfg write preserves adjacent halfword in word 1");
  }
  CheckEq(rd(0x100), 0x56781234u, "VirtIO config word 0 exact after 16-bit writes");
  CheckEq(rd(0x104), 0xDEF09ABCu, "VirtIO config word 1 exact after 16-bit writes");

  // Negative controls: unaligned control-register reads/writes (< 0x100) and out-of-range reads/writes (>= 0x140) MUST error
  auto expect_err = [&](uint16_t addr, bool we, uint32_t wdata, uint8_t wstrb, const char* msg) {
    dut.mmio_req_valid_i = 1; dut.mmio_req_we_i = we ? 1 : 0;
    dut.mmio_req_addr_i = addr; dut.mmio_req_wdata_i = wdata; dut.mmio_req_wstrb_i = wstrb;
    tick();
    dut.mmio_req_valid_i = 0; dut.mmio_req_we_i = 0; dut.mmio_req_wstrb_i = 0xFu;
    Check(dut.mmio_rsp_valid_o == 1 && dut.mmio_rsp_err_o == 1, msg);
  };
  expect_err(0x001, false, 0, 0xFu, "VirtIO unaligned read 0x001 (< 0x100) raises error");
  expect_err(0x002, false, 0, 0xFu, "VirtIO unaligned read 0x002 (< 0x100) raises error");
  expect_err(0x003, false, 0, 0xFu, "VirtIO unaligned read 0x003 (< 0x100) raises error");
  expect_err(0x071, false, 0, 0xFu, "VirtIO unaligned read 0x071 (Status+1) raises error");
  expect_err(0x0FE, false, 0, 0xFu, "VirtIO unaligned read 0x0FE (< 0x100) raises error");
  expect_err(0x071, true, 0x0000FF00u, 0x2u, "VirtIO unaligned write 0x071 (< 0x100) rejected cleanly");
  expect_err(0x072, true, 0xFFFF0000u, 0xCu, "VirtIO unaligned write 0x072 (< 0x100) rejected cleanly");
  expect_err(0x081, true, 0x0000AA00u, 0x2u, "VirtIO unaligned write 0x081 (< 0x100) rejected cleanly");
  expect_err(0x140, false, 0, 0xFu, "VirtIO out-of-range read 0x140 raises error");
  expect_err(0x141, false, 0, 0xFu, "VirtIO out-of-range read 0x141 raises error");
  expect_err(0x140, true, 0xDEADBEEFu, 0xFu, "VirtIO out-of-range write 0x140 rejected cleanly");
  expect_err(0x141, true, 0x0000BB00u, 0x2u, "VirtIO out-of-range unaligned write 0x141 rejected cleanly");
  CheckEq(rd(0x070), 1u | 2u | 8u | 4u, "VirtIO Status register uncorrupted after rejected unaligned <0x100 writes");
  CheckEq(rd(0x100), 0x56781234u, "VirtIO config word 0 uncorrupted after out-of-range writes");
}

}  // namespace

double sc_time_stamp() { return 0.0; }

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== Wave 21 Track 21-D SoC Infrastructure End-to-End Verification ===\n");

  RunAclintSyncTest<Vmosaic_aclint_h1,  1>("ACLINT-1H");
  RunAclintSyncTest<Vmosaic_aclint_h2,  2>("ACLINT-2H");
  RunAclintSyncTest<Vmosaic_aclint_h4,  4>("ACLINT-4H");
  RunAclintSyncTest<Vmosaic_aclint_h6,  6>("ACLINT-6H");
  RunAclintSyncTest<Vmosaic_aclint_h8,  8>("ACLINT-8H");
  RunAclintSyncTest<Vmosaic_aclint_h16, 16>("ACLINT-16H");
  RunAclintAsyncCdcTest();
  std::printf("  [PASS] Suite 1: ACLINT (1/2/4/6/8/16 harts + ASYNC_RTC Gray-CDC)\n");

  RunPlicTest();
  std::printf("  [PASS] Suite 2: PLIC (16 harts / 32 contexts / 64 sources)\n");

  RunAiaImsicAplicTest();
  std::printf("  [PASS] Suite 3: AIA IMSIC (Smaia/Ssaia/GEILEN=4, 8 & 16H) + APLIC MSI\n");

  RunJtagDtmDmTest();
  std::printf("  [PASS] Suite 4: IEEE 1149.1 JTAG TAP -> Async CDC DTM -> 16H Debug Module\n");

  RunUart16550Test();
  std::printf("  [PASS] Suite 5: 16550A UART (16B TX/RX FIFOs, Loopback, Prioritized IRQ)\n");

  RunVirtioMmioTest();
  std::printf("  [PASS] Suite 6: Modern VirtIO v2 MMIO & Split-Virtqueue DMA Engine\n");

  std::printf("TOTAL CHECKS: %d, ERRORS: %d\n", g_checks, g_errors);
  if (g_errors != 0) {
    std::fprintf(stderr, "FAIL: %d verification error(s)\n", g_errors);
    return 1;
  }
  std::printf("ALL SOC INFRASTRUCTURE SUITES PASSED!\n");
  return 0;
}
