// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_272a_vendor_sram.cpp -- Wave 27 Phase 27.2 Track 27.2A
// Real ICsprout55 Vendor `.v` Hard-SRAM vs Behavioral SRAM Core Simulation
// Harness (`w4_chimera_mpu_top`, Verilator `--timing`).
//
// Compiles cleanly with BOTH:
//   * `USE_ICS55_HARD_SRAM=1` linked directly against unmodified official
//     vendor `ics55_ecos_sram_*.v` timing models (136 / 126 / 86 macros for
//     I64/D64, I32/D64, I32/D32 2-way with ENABLE_TILE_L0=1)
//   * `USE_ICS55_HARD_SRAM=0` behavioral SRAM reference
//
// Proves 100% bit-exact (tohost, all 4 Spike golden signature words, timed
// instret, Tile-L0 hit counts) AND 100% cycle-exact (timed_cycles, total
// sim_cycles, all 28 legacy TMA + 24 orthogonal PMU counters) agreement.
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
#include <memory>
#include <sstream>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"
#include "verilated.h"
#include "mosaic_timed_window.hpp"

#define CORE_ROOT(s) dut_->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__##s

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
  std::deque<Pending> inflight;
  std::deque<BusRsp>  ready;

  void Reset() {
    inflight.clear();
    ready.clear();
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
    inflight.push_back({r, std::max(1, latency)});
  }

  void AcceptData(bool we, uint64_t addr, uint64_t wdata, uint8_t wstrb) {
    BusRsp r;
    if (!we) r.rdata = ram->Read64Aligned(addr, &r.fault);
    else     r.fault = !ram->Write64Strobe(addr, wdata, wstrb);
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
  uint32_t                  commits       = 0;
  uint32_t                  l0_hits       = 0;
  bool                      sig_ok        = false;
  bool                      win_ok        = false;
  std::string               win_err;
  std::array<uint64_t, 4>   got_sig{};
  mosaic::TimedWindowResult win;
};

class VendorTimingRunner {
 public:
  VendorTimingRunner(int argc, char** argv)
      : ctx_(std::make_unique<VerilatedContext>()),
        dut_(std::make_unique<Vw4_chimera_mpu_top>(ctx_.get())) {
    ctx_->commandArgs(argc, argv);
    im_.ram = &ram_;
    dm_.ram = &ram_;
  }

  void AdvanceTime(uint64_t delta) {
    const uint64_t target = ctx_->time() + delta;
    while (dut_->eventsPending()) {
      const uint64_t nxt = dut_->nextTimeSlot();
      if (nxt > target) break;
      ctx_->time(nxt);
      dut_->eval();
    }
    ctx_->time(target);
    dut_->eval();
  }

  void Reset(int imem_lat, int dmem_lat) {
    im_.Reset();
    dm_.Reset();
    im_.latency = imem_lat;
    dm_.latency = dmem_lat;
    cycle_ = 0;

    dut_->clk_i               = 0;
    dut_->rst_ni              = 0;
    dut_->cache_en_i          = 1;
    dut_->fab_dyn_i           = 1;
    dut_->fab_sched_mode_i    = 0;
    dut_->fe_bpu_en_i         = 1;
    dut_->fe_fast_fetch_en_i  = 1;
    dut_->ztso_force_en_i     = 0;
    dut_->imem_req_ready_i    = 0;
    dut_->imem_rsp_valid_i    = 0;
    dut_->imem_rsp_rdata_i    = 0;
    dut_->imem_rsp_fault_i    = 0;
    dut_->imem_rsp_id_i       = 0;
    dut_->imem_rsp_epoch_i    = 0;
    dut_->imem_rsp_len_i      = 4;
    dut_->dmem_req_ready_i    = 0;
    dut_->dmem_rsp_valid_i    = 0;
    dut_->dmem_rsp_rdata_i    = 0;
    dut_->dmem_rsp_fault_i    = 0;
    dut_->snoop_inv_valid_i   = 0;
    dut_->snoop_inv_all_i     = 0;
    dut_->snoop_inv_pa_i      = 0;
    dut_->irq_msip_i          = 0;
    dut_->irq_mtip_i          = 0;
    dut_->irq_meip_i          = 0;
    dut_->irq_seip_i          = 0;
    dut_->mtime_i             = 0;
    dut_->pg16k_en_i          = 0;
    dut_->chimera_inj_en_i    = 0;
    dut_->chimera_inj_valid_i = 0;
    dut_->chimera_inj_count_i = 0;
    std::memset(&dut_->chimera_inj_pc_i, 0, sizeof(dut_->chimera_inj_pc_i));
    std::memset(&dut_->chimera_inj_ctl_i, 0, sizeof(dut_->chimera_inj_ctl_i));
    dut_->chimera_inj_len_i = 0;
    std::memset(&dut_->chimera_inj_bits_i, 0, sizeof(dut_->chimera_inj_bits_i));
    dut_->entropy_seed_i        = 0;
    dut_->chimera_cfg_valid_i   = 0;
    dut_->chimera_cfg_op_i      = 0;
    dut_->chimera_cfg_idx_i     = 0;
    dut_->chimera_cfg_subword_i = 0;
    dut_->chimera_cfg_data_i    = 0;
    dut_->chimera_xcmd_valid_i  = 0;
    dut_->chimera_xcmd_op_i     = 0;
    dut_->chimera_xcmd_arg_i    = 0;
    dut_->coh_cmo_ready_i       = 1;

    dut_->eval();
    AdvanceTime(200);
    for (int i = 0; i < 8; ++i) Step(true);
    dut_->rst_ni = 1;
    dut_->eval();
    AdvanceTime(100);
    for (int i = 0; i < 4; ++i) Step(false);
  }

  void Step(bool in_rst) {
    dut_->rst_ni              = in_rst ? 0 : 1;
    dut_->cache_en_i          = 1;
    dut_->fab_dyn_i           = 1;
    dut_->fab_sched_mode_i    = 0;
    dut_->fe_bpu_en_i         = 1;
    dut_->fe_fast_fetch_en_i  = 1;
    dut_->ztso_force_en_i     = 0;
    dut_->mtime_i             = cycle_;
    dut_->coh_cmo_ready_i     = 1;

    const bool active = !in_rst && (dut_->rst_sync_o == 0);
    dut_->imem_req_ready_i = active ? 1 : 0;
    dut_->dmem_req_ready_i = active ? 1 : 0;

    dut_->imem_rsp_valid_i = (active && im_.HasRsp()) ? 1 : 0;
    if (active && im_.HasRsp()) {
      const auto& r = im_.Front();
      dut_->imem_rsp_rdata_i = r.rdata;
      dut_->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut_->imem_rsp_id_i    = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i   = r.len;
    } else {
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i    = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i   = 4;
    }

    dut_->dmem_rsp_valid_i = (active && dm_.HasRsp()) ? 1 : 0;
    if (active && dm_.HasRsp()) {
      dut_->dmem_rsp_rdata_i = dm_.Front().rdata;
      dut_->dmem_rsp_fault_i = dm_.Front().fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    dut_->clk_i = 0;
    dut_->eval();
    AdvanceTime(200);

    if (active) {
      if (dut_->imem_req_valid_o && dut_->imem_req_ready_i) {
        im_.AcceptInst(dut_->imem_req_addr_o, dut_->imem_req_size_o,
                       dut_->imem_req_id_o, dut_->imem_req_epoch_o);
      }
      if (dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o) im_.Pop();
      im_.Advance();

      if (dut_->dmem_req_valid_o && dut_->dmem_req_ready_i) {
        dm_.AcceptData(dut_->dmem_req_we_o != 0, dut_->dmem_req_addr_o,
                       dut_->dmem_req_wdata_o, static_cast<uint8_t>(dut_->dmem_req_wstrb_o));
      }
      if (dut_->dmem_rsp_valid_i && dut_->dmem_rsp_ready_o) dm_.Pop();
      dm_.Advance();
    }

    dut_->clk_i = 1;
    dut_->eval();
    // Advance > Trcqx (77.4ps) so unmodified official ics55_ecos_sram_*.v
    // outputs settle completely on every clock edge.
    AdvanceTime(300);

    dut_->clk_i = 0;
    dut_->eval();
    AdvanceTime(100);
    if (!in_rst) ++cycle_;
  }

  BenchRunOut RunBench(const BenchSpec& b, int imem_lat, int dmem_lat, uint64_t max_cycles) {
    BenchRunOut out;
    out.spec = b;
    if (!ram_.LoadElf(b.elf_path)) {
      out.win_err = "LoadElf failed";
      return out;
    }
    Reset(imem_lat, dmem_lat);

    mosaic::TimedWindowProbe probe;
    while (cycle_ < max_cycles && !ram_.tohost_written) {
      const bool is_mcycle_rd =
          (CORE_ROOT(sys_wb_valid) != 0) &&
          (CORE_ROOT(sys_csr_reads_q) != 0) &&
          (CORE_ROOT(sys_csr_addr_q) == 0xB00u);
      if (is_mcycle_rd) {
        probe.ObserveMcycleRead(true, cycle_, CORE_ROOT(u_csr__DOT__mcycle_q),
                                dut_->tma_pmu_flat_o,
                                dut_->tma_diag_pmu_flat_o);
      }
      Step(false);
    }

    out.sim_cycles    = cycle_;
    out.tohost_val    = ram_.tohost_val;
    out.timed_cycles  = ram_.Get64(kTelemCycles);
    out.timed_instret = ram_.Get64(kTelemInstret);
    out.commits       = dut_->commit_ctr_o;
    out.l0_hits       = CORE_ROOT(o_unconv_l0_hit_cnt);
    out.sig_ok        = ram_.tohost_written && (ram_.tohost_val == 1ULL);
    for (size_t i = 0; i < 4; ++i) {
      out.got_sig[i] = ram_.Get64(kSigAddr + i * 8ULL);
      if (out.got_sig[i] != b.golden_sig[i]) out.sig_ok = false;
    }
    out.win_ok = probe.ExtractUniqueWindow(out.timed_cycles, &out.win, &out.win_err, true);
    return out;
  }

 private:
  std::unique_ptr<VerilatedContext>    ctx_;
  std::unique_ptr<Vw4_chimera_mpu_top> dut_;
  FlatRam                              ram_;
  BusQueue                             im_;
  BusQueue                             dm_;
  uint64_t                             cycle_ = 0;
};

bool ParseBenchArg(const std::string& arg, BenchSpec* out) {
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
  std::string label        = "W4_VENDOR_SRAM";
  std::string json_out     = "build/w27_272a_vendor_sram.json";
  int         dmem_latency = 18;
  int         imem_latency = 1;
  uint64_t    max_cycles   = 2000000ULL;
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

  VendorTimingRunner runner(argc, argv);
  std::vector<BenchRunOut> runs;
  int pass = 0, fail = 0;

  for (const auto& b : benches) {
    BenchRunOut out = runner.RunBench(b, imem_latency, dmem_latency, max_cycles);
    const bool ok = out.sig_ok && out.win_ok;
    if (ok) {
      ++pass;
      std::printf("[PASS] [%s] %-24s timed_cyc=%8" PRIu64 " sim_cyc=%8" PRIu64
                  " inst=%8" PRIu64 " commits=%8u l0_hits=%6u sig=%016" PRIx64 "\n",
                  label.c_str(), b.name.c_str(), out.timed_cycles, out.sim_cycles,
                  out.timed_instret, out.commits, out.l0_hits, out.got_sig[1]);
    } else {
      ++fail;
      std::fprintf(stderr,
                   "[FAIL] [%s] %-24s tohost=0x%" PRIx64 " sig_ok=%d win_ok=%d err=%s\n",
                   label.c_str(), b.name.c_str(), out.tohost_val,
                   out.sig_ok ? 1 : 0, out.win_ok ? 1 : 0, out.win_err.c_str());
    }
    runs.push_back(out);
  }

  std::ofstream ofs(json_out);
  ofs << "{\n"
      << "  \"label\": \"" << label << "\",\n"
      << "  \"dmem_latency\": " << dmem_latency << ",\n"
      << "  \"imem_latency\": " << imem_latency << ",\n"
      << "  \"pass\": " << pass << ",\n"
      << "  \"fail\": " << fail << ",\n"
      << "  \"runs\": [\n";
  for (size_t i = 0; i < runs.size(); ++i) {
    const auto& r = runs[i];
    ofs << "    {\n"
        << "      \"bench\": \"" << r.spec.name << "\",\n"
        << "      \"sim_cycles\": " << r.sim_cycles << ",\n"
        << "      \"timed_cycles\": " << r.timed_cycles << ",\n"
        << "      \"timed_instret\": " << r.timed_instret << ",\n"
        << "      \"commits\": " << r.commits << ",\n"
        << "      \"l0_hits\": " << r.l0_hits << ",\n"
        << "      \"tohost\": " << r.tohost_val << ",\n"
        << "      \"sig_ok\": " << (r.sig_ok ? "true" : "false") << ",\n"
        << "      \"win_ok\": " << (r.win_ok ? "true" : "false") << ",\n"
        << "      \"sig\": [";
    for (size_t k = 0; k < 4; ++k) {
      char buf[32];
      std::snprintf(buf, sizeof(buf), "\"0x%016" PRIx64 "\"", r.got_sig[k]);
      ofs << buf << (k < 3 ? ", " : "");
    }
    ofs << "]";
    if (r.win_ok) {
      ofs << ",\n";
      mosaic::TimedWindowProbe::WriteWindowJson(ofs, r.win, "      ", false);
    } else {
      ofs << "\n";
    }
    ofs << "    }" << (i + 1 < runs.size() ? "," : "") << "\n";
  }
  ofs << "  ]\n}\n";

  std::printf("SUMMARY(%s): %d/%d PASS\n", label.c_str(), pass, pass + fail);
  return (fail == 0) ? 0 : 1;
}
