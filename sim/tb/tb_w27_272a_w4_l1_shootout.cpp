// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_272a_w4_l1_shootout.cpp -- Wave 27 Phase 27.2 Track 27.2A
// Standalone W4 L1 Area-Efficiency Shootout Harness (`w4_chimera_mpu_top`).
//
// Features:
//   * Uses `sim/tb/mosaic_timed_window.hpp` exact `mcycle`-edge probe with
//     full 28 legacy TMA + 24 orthogonal diagnostic PMU counters and strict
//     Top-Down L1 slot conservation & orthogonal invariant checks.
//   * Captures exact timed-window L1I/L1D hardware hit/miss/refill/writeback
//     events and external IMEM/DMEM bus beat counts.
//   * Supports configurable `--dmem-latency` (18, 40, ...), `--imem-latency`
//     (default 1 matching Wave 26 / Phase 27.1B baseline), and optional
//     `--imem-line-first-lat` (realistic L2 burst first-beat latency model).
//   * Verifies `tohost == 1` and all 4 Spike golden signature words on every
//     benchmark run; fails loudly on any signature, trap, or PMU invariant error.
// ============================================================================

#include <algorithm>
#include <array>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"
#include "verilated.h"
#include "mosaic_timed_window.hpp"

#define CORE_ROOT(s) sim.dut.rootp->w4_chimera_mpu_top__DOT__u_core__DOT__##s

namespace {

constexpr uint64_t kRamBase      = 0x80000000ULL;
constexpr uint64_t kRamSize      = 0x00200000ULL;
constexpr uint64_t kToHostAddr   = 0x80001000ULL;
constexpr uint64_t kSigAddr      = 0x80000400ULL;
constexpr uint64_t kTelemCycles  = 0x800010D8ULL;
constexpr uint64_t kTelemInstret = 0x800010E0ULL;

struct FlatRam {
  uint64_t base = kRamBase;
  std::vector<uint8_t> mem;
  bool tohost_written = false;
  uint64_t tohost_val = 0;

  FlatRam() : mem(kRamSize, 0) {}

  void Clear() {
    std::fill(mem.begin(), mem.end(), 0);
    tohost_written = false;
    tohost_val = 0;
  }

  bool InRange(uint64_t addr, uint64_t len) const {
    return (addr >= base) && ((addr - base) + len <= mem.size());
  }

  uint64_t Get64(uint64_t addr) const {
    if (!InRange(addr, 8)) return 0;
    const size_t off = static_cast<size_t>(addr - base);
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  uint64_t Read64Aligned(uint64_t addr, bool* fault) const {
    const uint64_t a = addr & ~7ULL;
    if (!InRange(a, 8)) {
      if (fault) *fault = true;
      return 0;
    }
    if (fault) *fault = false;
    return Get64(a);
  }

  uint64_t ReadSized(uint64_t addr, unsigned sz, bool* fault) const {
    const unsigned nb = 1u << std::min(sz, 3u);
    if (!InRange(addr, nb)) {
      if (fault) *fault = true;
      return 0;
    }
    if (fault) *fault = false;
    const size_t off = static_cast<size_t>(addr - base);
    uint64_t v = 0;
    for (unsigned i = 0; i < nb; ++i) v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
    return v;
  }

  bool Write64Strobe(uint64_t addr, uint64_t data, uint8_t strb) {
    const uint64_t a = addr & ~7ULL;
    if (!InRange(a, 8)) return false;
    const size_t off = static_cast<size_t>(a - base);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) mem[off + i] = static_cast<uint8_t>((data >> (8 * i)) & 0xFFu);
    }
    if (a == kToHostAddr && (strb & 1u) && (data != 0)) {
      tohost_written = true;
      tohost_val = data;
    }
    return true;
  }

  bool LoadElf(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs.is_open()) return false;
    std::vector<uint8_t> buf((std::istreambuf_iterator<char>(ifs)),
                             std::istreambuf_iterator<char>());
    if (buf.size() < 64) return false;
    auto rd16 = [&](size_t o) -> uint16_t {
      return uint16_t(buf[o]) | (uint16_t(buf[o + 1]) << 8);
    };
    auto rd32 = [&](size_t o) -> uint32_t {
      return uint32_t(buf[o]) | (uint32_t(buf[o + 1]) << 8) |
             (uint32_t(buf[o + 2]) << 16) | (uint32_t(buf[o + 3]) << 24);
    };
    auto rd64 = [&](size_t o) -> uint64_t {
      return uint64_t(rd32(o)) | (uint64_t(rd32(o + 4)) << 32);
    };
    const uint64_t e_phoff = rd64(32);
    const uint16_t e_phentsize = rd16(54);
    const uint16_t e_phnum = rd16(56);
    Clear();
    for (uint16_t i = 0; i < e_phnum; ++i) {
      const size_t ph = static_cast<size_t>(e_phoff + uint64_t(i) * e_phentsize);
      if (ph + 56 > buf.size()) return false;
      if (rd32(ph) != 1u) continue;
      const uint64_t p_offset = rd64(ph + 8);
      const uint64_t p_vaddr  = rd64(ph + 16);
      const uint64_t p_paddr  = rd64(ph + 24);
      const uint64_t p_filesz = rd64(ph + 32);
      const uint64_t p_memsz  = rd64(ph + 40);
      const uint64_t load_a   = (p_paddr >= base && p_paddr < base + mem.size()) ? p_paddr : p_vaddr;
      if (!InRange(load_a, p_memsz)) return false;
      if (p_filesz > 0) {
        if (p_offset + p_filesz > buf.size()) return false;
        std::memcpy(mem.data() + (load_a - base), buf.data() + p_offset,
                    static_cast<size_t>(p_filesz));
      }
      if (p_memsz > p_filesz) {
        std::memset(mem.data() + (load_a - base) + p_filesz, 0,
                    static_cast<size_t>(p_memsz - p_filesz));
      }
    }
    return true;
  }
};

struct BusRsp {
  uint64_t rdata = 0;
  bool     fault = false;
  uint32_t id    = 0;
  uint32_t epoch = 0;
  uint32_t len   = 4;
};

struct BusQueue {
  struct Pending {
    BusRsp rsp;
    int    left = 0;
  };
  FlatRam* ram = nullptr;
  int      latency = 1;
  int      line_first_lat = 0;
  uint64_t last_line = ~0ULL;
  uint64_t rd_beats = 0;
  uint64_t wr_beats = 0;
  std::deque<Pending> inflight;
  std::deque<BusRsp>  ready;

  void Reset() {
    inflight.clear();
    ready.clear();
    last_line = ~0ULL;
    rd_beats = 0;
    wr_beats = 0;
  }

  bool HasRsp() const { return !ready.empty(); }
  const BusRsp& Front() const { return ready.front(); }
  void Pop() { ready.pop_front(); }

  void AcceptInst(uint64_t addr, unsigned sz, uint32_t id, uint32_t epoch) {
    BusRsp r;
    r.id    = id;
    r.epoch = epoch;
    r.rdata = ram->ReadSized(addr, sz, &r.fault);
    r.len   = ((r.rdata & 3u) == 3u) ? 4u : 2u;
    int lat = latency;
    if (line_first_lat > 0) {
      const uint64_t line = addr >> 6;
      if (line != last_line) {
        lat = line_first_lat;
        last_line = line;
      } else {
        lat = 1;
      }
    }
    ++rd_beats;
    inflight.push_back({r, std::max(1, lat)});
  }

  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t wstrb) {
    BusRsp r;
    if (!we) {
      r.rdata = ram->Read64Aligned(addr, &r.fault);
      ++rd_beats;
    } else {
      r.fault = !ram->Write64Strobe(addr, wdata, wstrb);
      ++wr_beats;
    }
    inflight.push_back({r, std::max(1, latency)});
  }

  void Advance() {
    for (size_t i = 0; i < inflight.size();) {
      if (--inflight[i].left <= 0) {
        ready.push_back(inflight[i].rsp);
        inflight.erase(inflight.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }
};

struct CacheObs {
  uint64_t ic_miss_events = 0;
  uint64_t dc_hit_events  = 0;
  uint64_t dc_miss_events = 0;
  uint64_t dc_refill_ev   = 0;
  uint64_t dc_wb_events   = 0;
  uint64_t imem_rd_beats  = 0;
  uint64_t dmem_rd_beats  = 0;
  uint64_t dmem_wr_beats  = 0;

  static CacheObs Delta(const CacheObs& a, const CacheObs& b) {
    return {
        b.ic_miss_events - a.ic_miss_events,
        b.dc_hit_events  - a.dc_hit_events,
        b.dc_miss_events - a.dc_miss_events,
        b.dc_refill_ev   - a.dc_refill_ev,
        b.dc_wb_events   - a.dc_wb_events,
        b.imem_rd_beats  - a.imem_rd_beats,
        b.dmem_rd_beats  - a.dmem_rd_beats,
        b.dmem_wr_beats  - a.dmem_wr_beats,
    };
  }
};

struct W4MpuSim {
  Vw4_chimera_mpu_top dut;
  FlatRam             ram;
  BusQueue            im;
  BusQueue            dm;
  uint64_t            cycle = 0;

  W4MpuSim() {
    im.ram = &ram;
    dm.ram = &ram;
  }

  void Reset(int imem_lat, int dmem_lat, int imem_line_first_lat) {
    im.Reset();
    dm.Reset();
    im.latency = imem_lat;
    im.line_first_lat = imem_line_first_lat;
    dm.latency = dmem_lat;
    cycle = 0;

    dut.clk_i               = 0;
    dut.rst_ni              = 0;
    dut.cache_en_i          = 1;
    dut.fab_dyn_i           = 1;
    dut.fab_sched_mode_i    = 0;
    dut.fe_bpu_en_i         = 1;
    dut.fe_fast_fetch_en_i  = 1;
    dut.ztso_force_en_i     = 0;
    dut.imem_req_ready_i    = 0;
    dut.imem_rsp_valid_i    = 0;
    dut.imem_rsp_rdata_i    = 0;
    dut.imem_rsp_fault_i    = 0;
    dut.imem_rsp_id_i       = 0;
    dut.imem_rsp_epoch_i    = 0;
    dut.imem_rsp_len_i      = 4;
    dut.dmem_req_ready_i    = 0;
    dut.dmem_rsp_valid_i    = 0;
    dut.dmem_rsp_rdata_i    = 0;
    dut.dmem_rsp_fault_i    = 0;
    dut.snoop_inv_valid_i   = 0;
    dut.snoop_inv_all_i     = 0;
    dut.snoop_inv_pa_i      = 0;
    dut.irq_msip_i          = 0;
    dut.irq_mtip_i          = 0;
    dut.irq_meip_i          = 0;
    dut.irq_seip_i          = 0;
    dut.mtime_i             = 0;
    dut.pg16k_en_i          = 0;
    dut.chimera_inj_en_i    = 0;
    dut.chimera_inj_valid_i = 0;
    dut.chimera_inj_count_i = 0;
    std::memset(&dut.chimera_inj_pc_i, 0, sizeof(dut.chimera_inj_pc_i));
    std::memset(&dut.chimera_inj_ctl_i, 0, sizeof(dut.chimera_inj_ctl_i));
    dut.chimera_inj_len_i = 0;
    std::memset(&dut.chimera_inj_bits_i, 0, sizeof(dut.chimera_inj_bits_i));
    dut.entropy_seed_i        = 0;
    dut.chimera_cfg_valid_i   = 0;
    dut.chimera_cfg_op_i      = 0;
    dut.chimera_cfg_idx_i     = 0;
    dut.chimera_cfg_subword_i = 0;
    dut.chimera_cfg_data_i    = 0;
    dut.chimera_xcmd_valid_i  = 0;
    dut.chimera_xcmd_op_i     = 0;
    dut.chimera_xcmd_arg_i    = 0;
    dut.coh_cmo_ready_i       = 1;

    dut.rst_ni = 1;
    dut.eval();
    dut.rst_ni = 0;
    dut.eval();
    for (int i = 0; i < 8; ++i) Step(true);
    dut.rst_ni = 1;
    dut.eval();
    for (int i = 0; i < 4; ++i) Step(false);
  }

  void Step(bool in_rst = false) {
    dut.rst_ni              = in_rst ? 0 : 1;
    dut.cache_en_i          = 1;
    dut.fab_dyn_i           = 1;
    dut.fab_sched_mode_i    = 0;
    dut.fe_bpu_en_i         = 1;
    dut.fe_fast_fetch_en_i  = 1;
    dut.ztso_force_en_i     = 0;
    dut.mtime_i             = cycle;
    dut.coh_cmo_ready_i     = 1;

    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.imem_req_ready_i = active ? 1 : 0;
    dut.dmem_req_ready_i = active ? 1 : 0;

    dut.imem_rsp_valid_i = (active && im.HasRsp()) ? 1 : 0;
    if (active && im.HasRsp()) {
      const auto& r = im.Front();
      dut.imem_rsp_rdata_i = r.rdata;
      dut.imem_rsp_fault_i = r.fault ? 1 : 0;
      dut.imem_rsp_id_i    = r.id;
      dut.imem_rsp_epoch_i = r.epoch;
      dut.imem_rsp_len_i   = r.len;
    } else {
      dut.imem_rsp_rdata_i = 0;
      dut.imem_rsp_fault_i = 0;
      dut.imem_rsp_id_i    = 0;
      dut.imem_rsp_epoch_i = 0;
      dut.imem_rsp_len_i   = 4;
    }

    dut.dmem_rsp_valid_i = (active && dm.HasRsp()) ? 1 : 0;
    if (active && dm.HasRsp()) {
      dut.dmem_rsp_rdata_i = dm.Front().rdata;
      dut.dmem_rsp_fault_i = dm.Front().fault ? 1 : 0;
    } else {
      dut.dmem_rsp_rdata_i = 0;
      dut.dmem_rsp_fault_i = 0;
    }

    dut.clk_i = 0;
    dut.eval();

    if (active) {
      if (dut.imem_req_valid_o && dut.imem_req_ready_i) {
        im.AcceptInst(dut.imem_req_addr_o, dut.imem_req_size_o,
                      dut.imem_req_id_o, dut.imem_req_epoch_o);
      }
      if (dut.imem_rsp_valid_i && dut.imem_rsp_ready_o) im.Pop();
      im.Advance();

      if (dut.dmem_req_valid_o && dut.dmem_req_ready_i) {
        dm.AcceptData(dut.dmem_req_we_o != 0, dut.dmem_req_addr_o,
                      dut.dmem_req_wdata_o, static_cast<uint8_t>(dut.dmem_req_wstrb_o));
      }
      if (dut.dmem_rsp_valid_i && dut.dmem_rsp_ready_o) dm.Pop();
      dm.Advance();
    }

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    if (!in_rst) ++cycle;
  }
};

struct BenchSpec {
  std::string name;
  std::string elf_path;
  std::array<uint64_t, 4> golden_sig{};
};

struct BenchRunOut {
  BenchSpec                 spec;
  uint64_t                  sim_cycles    = 0;
  uint64_t                  timed_cycles  = 0;
  uint64_t                  timed_instret = 0;
  uint64_t                  tohost_val    = 0;
  bool                      sig_ok        = false;
  bool                      win_ok        = false;
  std::string               win_err;
  std::array<uint64_t, 4>   got_sig{};
  mosaic::TimedWindowResult win;
  CacheObs                  cache_win;
};

bool ParseBenchArg(const std::string& arg, BenchSpec* out) {
  // Format: name=elf_path:sig0,sig1,sig2,sig3
  const auto eq = arg.find('=');
  if (eq == std::string::npos) return false;
  out->name = arg.substr(0, eq);
  const std::string rest = arg.substr(eq + 1);
  const auto colon = rest.rfind(':');
  if (colon == std::string::npos) return false;
  out->elf_path = rest.substr(0, colon);
  const std::string sigs = rest.substr(colon + 1);
  std::stringstream ss(sigs);
  for (size_t i = 0; i < 4; ++i) {
    std::string tok;
    if (!std::getline(ss, tok, ',')) return false;
    out->golden_sig[i] = std::strtoull(tok.c_str(), nullptr, 16);
  }
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string label               = "W4_L1";
  std::string json_out            = "build/w27_272a_shootout.json";
  int         dmem_latency        = 18;
  int         imem_latency        = 1;
  int         imem_line_first_lat = 0;
  uint64_t    max_cycles          = 4000000ULL;
  std::vector<BenchSpec> benches;

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--label") == 0 && i + 1 < argc) {
      label = argv[++i];
    } else if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    } else if (std::strcmp(argv[i], "--dmem-latency") == 0 && i + 1 < argc) {
      dmem_latency = std::max(1, std::atoi(argv[++i]));
    } else if (std::strcmp(argv[i], "--imem-latency") == 0 && i + 1 < argc) {
      imem_latency = std::max(1, std::atoi(argv[++i]));
    } else if (std::strcmp(argv[i], "--imem-line-first-lat") == 0 && i + 1 < argc) {
      imem_line_first_lat = std::max(0, std::atoi(argv[++i]));
    } else if (std::strcmp(argv[i], "--max-cycles") == 0 && i + 1 < argc) {
      max_cycles = std::strtoull(argv[++i], nullptr, 10);
    } else if (std::strcmp(argv[i], "--bench") == 0 && i + 1 < argc) {
      BenchSpec b;
      if (!ParseBenchArg(argv[++i], &b)) {
        std::cerr << "[FAIL] Malformed --bench argument: " << argv[i] << "\n";
        return 2;
      }
      benches.push_back(b);
    }
  }

  if (benches.empty()) {
    std::cerr << "[FAIL] No --bench arguments supplied\n";
    return 2;
  }

  W4MpuSim sim;
  std::vector<BenchRunOut> runs;
  int pass = 0, fail = 0;

  for (const auto& b : benches) {
    if (!sim.ram.LoadElf(b.elf_path)) {
      std::cerr << "[FAIL] LoadElf failed: " << b.elf_path << "\n";
      return 1;
    }
    sim.Reset(imem_latency, dmem_latency, imem_line_first_lat);

    mosaic::TimedWindowProbe probe;
    std::vector<CacheObs>    obs_edges;
    CacheObs                 obs_cur;

    while (sim.cycle < max_cycles && !sim.ram.tohost_written) {
      const bool is_mcycle_rd =
          (CORE_ROOT(sys_wb_valid) != 0) &&
          (CORE_ROOT(sys_csr_reads_q) != 0) &&
          (CORE_ROOT(sys_csr_addr_q) == 0xB00u);
      if (is_mcycle_rd) {
        obs_cur.imem_rd_beats = sim.im.rd_beats;
        obs_cur.dmem_rd_beats = sim.dm.rd_beats;
        obs_cur.dmem_wr_beats = sim.dm.wr_beats;
        probe.ObserveMcycleRead(true, sim.cycle, CORE_ROOT(u_csr__DOT__mcycle_q),
                                sim.dut.tma_pmu_flat_o,
                                sim.dut.tma_diag_pmu_flat_o);
        obs_edges.push_back(obs_cur);
      }
      if (!sim.dut.wfi_halt_o && (sim.dut.rst_sync_o == 0)) {
        if (CORE_ROOT(ic_miss_p) != 0)   ++obs_cur.ic_miss_events;
        if (CORE_ROOT(dc_hit_p) != 0)    ++obs_cur.dc_hit_events;
        if (CORE_ROOT(dc_miss_p) != 0)   ++obs_cur.dc_miss_events;
        if (CORE_ROOT(dc_refill_p) != 0) ++obs_cur.dc_refill_ev;
        if (CORE_ROOT(dc_wb_p) != 0)     ++obs_cur.dc_wb_events;
      }
      sim.Step(false);
    }

    BenchRunOut out;
    out.spec          = b;
    out.sim_cycles    = sim.cycle;
    out.tohost_val    = sim.ram.tohost_val;
    out.timed_cycles  = sim.ram.Get64(kTelemCycles);
    out.timed_instret = sim.ram.Get64(kTelemInstret);
    out.sig_ok        = sim.ram.tohost_written && (sim.ram.tohost_val == 1ULL);
    for (size_t i = 0; i < 4; ++i) {
      out.got_sig[i] = sim.ram.Get64(kSigAddr + i * 8ULL);
      if (out.got_sig[i] != b.golden_sig[i]) out.sig_ok = false;
    }

    out.win_ok = probe.ExtractUniqueWindow(out.timed_cycles, &out.win, &out.win_err, true);
    if (out.win_ok) {
      out.cache_win = CacheObs::Delta(obs_edges[out.win.start_edge_idx],
                                      obs_edges[out.win.end_edge_idx]);
    }

    const bool ok = out.sig_ok && out.win_ok;
    if (ok) {
      ++pass;
      const auto& c = out.win.core;
      const auto& d = out.win.diag;
      const double ipc = (out.timed_cycles > 0)
          ? (double(out.timed_instret) / double(out.timed_cycles)) : 0.0;
      std::printf("[PASS] %-24s cyc=%8" PRIu64 " inst=%8" PRIu64 " ipc=%.3f "
                  "ic_miss=%6" PRIu64 " ic_cyc=%7u dc_miss=%6" PRIu64 " dc_wb=%5" PRIu64
                  " jalr=%5u btb_m=%5u ftq_e=%6u phys_sq=%6u\n",
                  b.name.c_str(), out.timed_cycles, out.timed_instret, ipc,
                  out.cache_win.ic_miss_events, c.fe_icache_miss_cyc(),
                  out.cache_win.dc_miss_events, out.cache_win.dc_wb_events,
                  d.redir_indir_jalr_cnt(), d.btb_miss_cnt(), d.ftq_empty_cyc(),
                  d.phys_sq_full_cyc());
    } else {
      ++fail;
      std::fprintf(stderr,
                   "[FAIL] %-24s tohost=0x%" PRIx64 " sig_ok=%d win_ok=%d cyc=%" PRIu64
                   " sim_cyc=%" PRIu64 " err=%s\n",
                   b.name.c_str(), out.tohost_val, out.sig_ok ? 1 : 0,
                   out.win_ok ? 1 : 0, out.timed_cycles, out.sim_cycles,
                   out.win_err.c_str());
      if (!out.sig_ok) {
        std::fprintf(stderr, "   got sig : %016" PRIx64 " %016" PRIx64 " %016" PRIx64 " %016" PRIx64 "\n",
                     out.got_sig[0], out.got_sig[1], out.got_sig[2], out.got_sig[3]);
        std::fprintf(stderr, "   exp sig : %016" PRIx64 " %016" PRIx64 " %016" PRIx64 " %016" PRIx64 "\n",
                     b.golden_sig[0], b.golden_sig[1], b.golden_sig[2], b.golden_sig[3]);
      }
    }
    runs.push_back(out);
  }

  std::ofstream ofs(json_out);
  ofs << "{\n"
      << "  \"label\": \"" << label << "\",\n"
      << "  \"dmem_latency\": " << dmem_latency << ",\n"
      << "  \"imem_latency\": " << imem_latency << ",\n"
      << "  \"imem_line_first_lat\": " << imem_line_first_lat << ",\n"
      << "  \"pass\": " << pass << ",\n"
      << "  \"fail\": " << fail << ",\n"
      << "  \"runs\": [\n";
  for (size_t i = 0; i < runs.size(); ++i) {
    const auto& r = runs[i];
    ofs << "    {\n"
        << "      \"bench\": \"" << r.spec.name << "\",\n"
        << "      \"elf\": \"" << r.spec.elf_path << "\",\n"
        << "      \"sim_cycles\": " << r.sim_cycles << ",\n"
        << "      \"timed_cycles\": " << r.timed_cycles << ",\n"
        << "      \"timed_instret\": " << r.timed_instret << ",\n"
        << "      \"tohost\": " << r.tohost_val << ",\n"
        << "      \"sig_ok\": " << (r.sig_ok ? "true" : "false") << ",\n"
        << "      \"win_ok\": " << (r.win_ok ? "true" : "false") << ",\n"
        << "      \"cache_obs\": {\n"
        << "        \"ic_miss_events\": " << r.cache_win.ic_miss_events << ",\n"
        << "        \"dc_hit_events\": " << r.cache_win.dc_hit_events << ",\n"
        << "        \"dc_miss_events\": " << r.cache_win.dc_miss_events << ",\n"
        << "        \"dc_refill_events\": " << r.cache_win.dc_refill_ev << ",\n"
        << "        \"dc_wb_events\": " << r.cache_win.dc_wb_events << ",\n"
        << "        \"imem_rd_beats\": " << r.cache_win.imem_rd_beats << ",\n"
        << "        \"dmem_rd_beats\": " << r.cache_win.dmem_rd_beats << ",\n"
        << "        \"dmem_wr_beats\": " << r.cache_win.dmem_wr_beats << "\n"
        << "      }";
    if (r.win_ok) {
      ofs << ",\n";
      mosaic::TimedWindowProbe::WriteWindowJson(ofs, r.win, "      ", false);
    } else {
      ofs << "\n";
    }
    ofs << "    }" << (i + 1 < runs.size() ? "," : "") << "\n";
  }
  ofs << "  ]\n}\n";

  std::printf("SUMMARY(%s, dmem=%d, imem=%d, first=%d): %d/%d PASS\n",
              label.c_str(), dmem_latency, imem_latency, imem_line_first_lat,
              pass, pass + fail);
  return (fail == 0) ? 0 : 1;
}
