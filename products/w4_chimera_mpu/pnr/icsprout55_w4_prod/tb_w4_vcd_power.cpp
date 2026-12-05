// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_vcd_power.cpp -- Fixed-ELF VCD Activity Capture Harness for
// `w4_chimera_mpu_axi4_top` (`SKU=W4_STD_PROD`, `hw_cfg_hash64=0x75b80555d788dd1f`).
//
// Runs a fixed RV64 benchmark ELF (default: coremark_perf_rva23.elf), checks
// all 4 Spike-golden signature words, and dumps a real Verilator VCD waveform
// over a fixed steady-state execution window (`--vcd-start`, `--vcd-end`) plus
// exact instruction-retire / cache-activity counts for OpenSTA `read_vcd`
// power and energy/work computation.
// ============================================================================

#include <verilated.h>
#include <verilated_vcd_c.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>

#include "Vw4_chimera_mpu_axi4_top.h"
#include "tb_w4_common.h"

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  const char* elf_path = nullptr;
  const char* vcd_path = nullptr;
  uint64_t vcd_start = 8000;
  uint64_t vcd_end   = 9000;
  uint64_t max_cycles = 250000;
  uint64_t clk_period_ps = 4000;  // 250 MHz default (4.0 ns = 4000 ps)
  uint64_t exp_sig[4] = {0, 0, 0, 0};
  bool check_sig = false;

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--elf") == 0 && i + 1 < argc) elf_path = argv[++i];
    else if (std::strcmp(argv[i], "--vcd") == 0 && i + 1 < argc) vcd_path = argv[++i];
    else if (std::strcmp(argv[i], "--vcd-start") == 0 && i + 1 < argc) vcd_start = std::strtoull(argv[++i], nullptr, 0);
    else if (std::strcmp(argv[i], "--vcd-end") == 0 && i + 1 < argc) vcd_end = std::strtoull(argv[++i], nullptr, 0);
    else if (std::strcmp(argv[i], "--max-cycles") == 0 && i + 1 < argc) max_cycles = std::strtoull(argv[++i], nullptr, 0);
    else if (std::strcmp(argv[i], "--period-ps") == 0 && i + 1 < argc) clk_period_ps = std::strtoull(argv[++i], nullptr, 0);
    else if (std::strcmp(argv[i], "--sig0") == 0 && i + 1 < argc) { exp_sig[0] = std::strtoull(argv[++i], nullptr, 0); check_sig = true; }
    else if (std::strcmp(argv[i], "--sig1") == 0 && i + 1 < argc) { exp_sig[1] = std::strtoull(argv[++i], nullptr, 0); check_sig = true; }
    else if (std::strcmp(argv[i], "--sig2") == 0 && i + 1 < argc) { exp_sig[2] = std::strtoull(argv[++i], nullptr, 0); check_sig = true; }
    else if (std::strcmp(argv[i], "--sig3") == 0 && i + 1 < argc) { exp_sig[3] = std::strtoull(argv[++i], nullptr, 0); check_sig = true; }
  }

  if (!elf_path || !vcd_path) {
    std::fprintf(stderr, "Usage: %s --elf <path> --vcd <out.vcd> [--vcd-start N] [--vcd-end N] [--period-ps P]\n", argv[0]);
    return 2;
  }

  w4_tb::FlatRam ram;
  uint64_t entry = 0;
  if (!ram.LoadElf64(elf_path, &entry)) {
    std::fprintf(stderr, "FAIL: LoadElf64(%s) failed\n", elf_path);
    return 1;
  }

  Verilated::traceEverOn(true);
  auto dut = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  auto tfp = std::make_unique<VerilatedVcdC>();
  dut->trace(tfp.get(), 10);
  tfp->set_time_unit("1ps");
  tfp->set_time_resolution("1ps");
  tfp->open(vcd_path);

  dut->clk_i              = 0;
  dut->rst_ni             = 0;
  dut->cache_en_i         = 1;
  dut->fab_dyn_i          = 1;
  dut->fab_sched_mode_i   = 0;
  dut->fe_bpu_en_i        = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->ztso_force_en_i    = 0;
  dut->snoop_inv_valid_i  = 0;
  dut->snoop_inv_all_i    = 0;
  dut->snoop_inv_pa_i     = 0;
  dut->irq_msip_i         = 0;
  dut->irq_mtip_i         = 0;
  dut->irq_meip_i         = 0;
  dut->irq_seip_i         = 0;
  dut->mtime_i            = 0;
  dut->eval();

  if (!w4_tb::VerifySkuGeometry(*dut, "w4_vcd_power")) {
    return 1;
  }

  struct AxiRdTxn {
    uint8_t  id = 0;
    uint64_t addr = 0;
    uint8_t  len = 0;
    uint8_t  beat = 0;
    uint8_t  lock = 0;
    int      delay = 0;
  };
  std::deque<AxiRdTxn> rd_q;
  bool     aw_captured = false;
  bool     w_last_seen = false;
  uint8_t  wr_id = 0;
  uint64_t wr_addr = 0;
  uint8_t  wr_len = 0;
  uint8_t  wr_lock = 0;
  uint64_t wr_data_buf[8] = {0};
  uint8_t  wr_strb_buf[8] = {0};
  uint8_t  wr_w_cnt = 0;
  bool     b_active = false;
  int      b_delay = 0;
  uint8_t  b_id = 0;
  uint8_t  b_resp = 0;

  uint64_t cyc = 0;
  uint64_t vcd_time_ps = 0;
  uint64_t win_commits_start = 0;
  uint64_t win_commits_end   = 0;
  uint64_t win_ar_beats = 0, win_aw_beats = 0;
  bool     captured_start = false, captured_end = false;
  bool     done = false;
  uint64_t drain_after_tohost = 0;
  const uint64_t half_ps = clk_period_ps / 2;

  for (; cyc < max_cycles; ++cyc) {
    const bool in_reset = (cyc < 6);
    dut->rst_ni             = in_reset ? 0 : 1;
    dut->cache_en_i         = 1;
    dut->fab_dyn_i          = 1;
    dut->fe_bpu_en_i        = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->mtime_i            = 0x100000000ull + cyc;

    dut->m_axi_arready_i = (!in_reset && (rd_q.size() < 4u)) ? 1 : 0;
    dut->m_axi_awready_i = (!in_reset && !aw_captured && !b_active) ? 1 : 0;
    dut->m_axi_wready_i  = (!in_reset && !w_last_seen && (wr_w_cnt < 8u) && !b_active) ? 1 : 0;

    if (!in_reset && !rd_q.empty() && (rd_q.front().delay == 0)) {
      const AxiRdTxn& r = rd_q.front();
      bool fault = false;
      const uint64_t beat_addr = r.addr + static_cast<uint64_t>(r.beat) * 8ull;
      dut->m_axi_rvalid_i = 1;
      dut->m_axi_rid_i    = r.id;
      dut->m_axi_rdata_i  = ram.Read64Aligned(beat_addr, &fault);
      dut->m_axi_rresp_i  = fault ? 2 : (r.lock ? 1 : 0);
      dut->m_axi_rlast_i  = (r.beat == r.len) ? 1 : 0;
    } else {
      dut->m_axi_rvalid_i = 0;
      dut->m_axi_rid_i    = 0;
      dut->m_axi_rdata_i  = 0;
      dut->m_axi_rresp_i  = 0;
      dut->m_axi_rlast_i  = 0;
    }

    dut->m_axi_bvalid_i = (!in_reset && b_active && (b_delay == 0)) ? 1 : 0;
    dut->m_axi_bid_i    = b_id;
    dut->m_axi_bresp_i  = b_resp;

    dut->eval();

    const bool in_win = (cyc >= vcd_start && cyc < vcd_end);
    if (cyc == vcd_start && !captured_start) {
      win_commits_start = dut->commit_ctr_o;
      captured_start = true;
    }

    if (!in_reset) {
      if (!rd_q.empty()) {
        if (rd_q.front().delay > 0) --rd_q.front().delay;
        else if (dut->m_axi_rvalid_i && dut->m_axi_rready_o) {
          if (rd_q.front().beat == rd_q.front().len) rd_q.pop_front();
          else ++rd_q.front().beat;
        }
      }
      if (dut->m_axi_arvalid_o && dut->m_axi_arready_i) {
        if (in_win) ++win_ar_beats;
        AxiRdTxn r;
        r.id = dut->m_axi_arid_o;
        r.addr = dut->m_axi_araddr_o;
        r.len = dut->m_axi_arlen_o;
        r.beat = 0;
        r.lock = dut->m_axi_arlock_o;
        r.delay = 0;
        rd_q.push_back(r);
      }
      if (b_active) {
        if (b_delay > 0) --b_delay;
        else if (dut->m_axi_bvalid_i && dut->m_axi_bready_o) b_active = false;
      }
      if (!aw_captured && !b_active && dut->m_axi_awvalid_o && dut->m_axi_awready_i) {
        if (in_win) ++win_aw_beats;
        aw_captured = true;
        wr_id = dut->m_axi_awid_o;
        wr_addr = dut->m_axi_awaddr_o;
        wr_len = dut->m_axi_awlen_o;
        wr_lock = dut->m_axi_awlock_o;
      }
      if (!w_last_seen && !b_active && dut->m_axi_wvalid_o && dut->m_axi_wready_i) {
        if (wr_w_cnt < 8u) {
          wr_data_buf[wr_w_cnt] = dut->m_axi_wdata_o;
          wr_strb_buf[wr_w_cnt] = dut->m_axi_wstrb_o;
          ++wr_w_cnt;
        }
        if (dut->m_axi_wlast_o) w_last_seen = true;
      }
      if (aw_captured && w_last_seen && !b_active) {
        bool fault = false;
        const uint8_t beats = static_cast<uint8_t>(wr_len + 1u);
        for (uint8_t b = 0; b < beats && b < wr_w_cnt; ++b) {
          if (!ram.Write64Strobe(wr_addr + static_cast<uint64_t>(b) * 8ull, wr_data_buf[b], wr_strb_buf[b])) fault = true;
        }
        aw_captured = false;
        w_last_seen = false;
        wr_w_cnt = 0;
        b_active = true;
        b_delay = 0;
        b_id = wr_id;
        b_resp = fault ? 2 : (wr_lock ? 1 : 0);
      }
    }

    // Rising edge
    dut->clk_i = 1;
    dut->eval();
    if (in_win) {
      tfp->dump(vcd_time_ps);
      vcd_time_ps += half_ps;
    }
    // Falling edge
    dut->clk_i = 0;
    dut->eval();
    if (in_win) {
      tfp->dump(vcd_time_ps);
      vcd_time_ps += half_ps;
    }

    if (cyc + 1 == vcd_end && !captured_end) {
      win_commits_end = dut->commit_ctr_o;
      captured_end = true;
    }

    if (ram.tohost_written()) {
      if (drain_after_tohost == 0) drain_after_tohost = 16;
      else if (--drain_after_tohost == 0) {
        done = true;
        break;
      }
    }
  }

  if (!captured_end) {
    win_commits_end = dut->commit_ctr_o;
    vcd_end = cyc;
  }
  tfp->close();

  bool fault = false;
  uint64_t got_sig[4];
  for (int i = 0; i < 4; ++i) {
    got_sig[i] = ram.Read64Aligned(0x80000400ull + static_cast<uint64_t>(i) * 8ull, &fault);
  }
  bool sig_ok = done && (ram.tohost_val() == 1ull);
  if (check_sig) {
    for (int i = 0; i < 4; ++i) {
      if (got_sig[i] != exp_sig[i]) sig_ok = false;
    }
  }

  const uint64_t win_cycles = (vcd_end > vcd_start) ? (vcd_end - vcd_start) : 0;
  const uint64_t win_commits = (win_commits_end >= win_commits_start) ? (win_commits_end - win_commits_start) : 0;
  std::printf("VCD_POWER_SUMMARY elf=%s total_cycles=%llu total_commits=%u tohost=%llu sig_ok=%d "
              "vcd_start=%llu vcd_end=%llu win_cycles=%llu win_commits=%llu win_ipc=%.4f "
              "win_ar_beats=%llu win_aw_beats=%llu period_ps=%llu vcd_duration_ns=%.1f\n",
              elf_path,
              static_cast<unsigned long long>(cyc),
              dut->commit_ctr_o,
              static_cast<unsigned long long>(ram.tohost_val()),
              sig_ok ? 1 : 0,
              static_cast<unsigned long long>(vcd_start),
              static_cast<unsigned long long>(vcd_end),
              static_cast<unsigned long long>(win_cycles),
              static_cast<unsigned long long>(win_commits),
              win_cycles ? (static_cast<double>(win_commits) / static_cast<double>(win_cycles)) : 0.0,
              static_cast<unsigned long long>(win_ar_beats),
              static_cast<unsigned long long>(win_aw_beats),
              static_cast<unsigned long long>(clk_period_ps),
              static_cast<double>(vcd_time_ps) / 1000.0);
  return sig_ok ? 0 : 1;
}
