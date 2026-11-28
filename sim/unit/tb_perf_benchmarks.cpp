// ============================================================================
// tb_perf_benchmarks.cpp -- Verilator Performance Profiling & Benchmark Runner
//
// Drives Vmosaic_unconv_core_tb on any bare-metal RISC-V ELF (--elf <path>) or
// built-in profile smoke suite (--smoke), validates tohost == 1, .signature
// (0x80000400), and RAM console buffer (0x800010F0..0x80005000), and emits
// detailed cycle/instret/IPC/CoreMark-per-MHz/DMIPS-per-MHz/B1-B4 telemetry.
//
// ZERO QEMU! Golden verification comes from native Spike + self-checks.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iomanip>
#include <sstream>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>

#include "Vmosaic_unconv_core_tb.h"

#include "bus_reset_gate.h"
#include "elf_loader.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;
using mosaic::Options;
using mosaic::Reporter;

namespace {

constexpr int kResetCycles = 8;
constexpr int kDrainCyclesUncached = 128;
constexpr int kDrainCyclesCached = 1024;
constexpr uint64_t kStallCycles = 300000;

constexpr uint64_t kTrapMcauseAddr = 0x800010C0ULL;
constexpr uint64_t kTrapMepcAddr   = 0x800010C8ULL;
constexpr uint64_t kTrapMtvalAddr  = 0x800010D0ULL;
constexpr uint64_t kTelemCyclesAddr  = 0x800010D8ULL;
constexpr uint64_t kTelemInstretAddr = 0x800010E0ULL;
constexpr uint64_t kTelemItersAddr   = 0x800010E8ULL;
constexpr uint64_t kConsoleLenAddr   = 0x800010F0ULL;
constexpr uint64_t kConsoleBufAddr   = 0x80001100ULL;
constexpr uint64_t kConsoleMaxCap    = 0x00003F00ULL;

constexpr uint64_t kStampCoremark  = 0x434f52454d41524bULL;
constexpr uint64_t kStampDhrystone = 0x4448525953544f4eULL;
constexpr uint64_t kStampFpVec     = 0x46505645434f4b31ULL;
constexpr uint64_t kStampGeneral   = 0x47454e5354524553ULL;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

std::string Dec(uint64_t v) { return std::to_string(v); }
std::string Hex64(uint64_t v) { return mosaic::Hex(v); }

std::string JsonEscape(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (unsigned char c : s) {
    switch (c) {
      case '"':  out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", unsigned(c));
          out += buf;
        } else {
          out.push_back(char(c));
        }
    }
  }
  return out;
}

bool ParseBool01(const char* val, bool* out) {
  if (std::strcmp(val, "0") == 0) {
    *out = false;
    return true;
  }
  if (std::strcmp(val, "1") == 0) {
    *out = true;
    return true;
  }
  return false;
}

bool ParseInt(const char* val, int* out) {
  if (val == nullptr || *val == '\0') return false;
  char* end = nullptr;
  long parsed = std::strtol(val, &end, 10);
  if (end == val || *end != '\0' || parsed < 0 || parsed > 100000) return false;
  *out = int(parsed);
  return true;
}

template <typename T>
typename std::enable_if<std::is_integral<T>::value, uint64_t>::type PayloadLane64(
    T val, uint32_t lane) {
  return (lane == 0) ? uint64_t(val) : 0ull;
}

template <typename Wide>
typename std::enable_if<!std::is_integral<Wide>::value, uint64_t>::type PayloadLane64(
    const Wide& wide, uint32_t lane) {
  return uint64_t(wide[lane * 2]) | (uint64_t(wide[lane * 2 + 1]) << 32);
}

// ============================================================================
// Configurable-Latency Memory Port Model (id/epoch preserving)
// ============================================================================
struct Rsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint32_t len = 4;
};

class Bus {
 public:
  struct Req {
    bool we = false;
    uint64_t addr = 0;
    unsigned size = 0;
    uint64_t wdata = 0;
    uint8_t wstrb = 0;
    bool inst = false;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  Bus(MemoryModel* mem, int latency) : mem_(mem), latency_(latency < 1 ? 1 : latency) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
    accepted_ = 0;
  }
  bool HasRsp() const { return !ready_.empty(); }
  const Rsp& Current() const { return ready_.front(); }
  uint64_t accepted() const { return accepted_; }

  void Accept(const Req& r) {
    ++accepted_;
    inflight_.push_back({Perform(r), latency_});
  }
  void Pop() { ready_.pop_front(); }
  void Advance() {
    for (size_t idx = 0; idx < inflight_.size();) {
      if (--inflight_[idx].left <= 0) {
        ready_.push_back(inflight_[idx].rsp);
        inflight_.erase(inflight_.begin() + long(idx));
      } else {
        ++idx;
      }
    }
  }

 private:
  struct Entry {
    Rsp rsp;
    int left = 0;
  };

  uint64_t ReadWindow(uint64_t base, bool* ok) {
    uint64_t v = 0;
    for (unsigned idx = 0; idx < 8; idx++) {
      uint64_t byte = 0;
      if (mem_->Read(base + idx, 1, &byte) != AccessStatus::kOk) {
        *ok = false;
        return 0;
      }
      v |= (byte & 0xffull) << (8 * idx);
    }
    return v;
  }

  Rsp Perform(const Req& r) {
    Rsp resp;
    resp.id = r.id;
    resp.epoch = r.epoch;
    if (r.inst) {
      const unsigned nbytes = 1u << r.size;
      uint64_t v = 0;
      for (unsigned idx = 0; idx < nbytes; idx++) {
        uint64_t byte = 0;
        if (mem_->Read(r.addr + idx, 1, &byte) != AccessStatus::kOk) {
          resp.fault = true;
          return resp;
        }
        v |= (byte & 0xffull) << (8 * idx);
      }
      resp.rdata = v;
      resp.len = ((v & 3u) == 3u) ? 4u : 2u;
      return resp;
    }
    const uint64_t base = r.addr & ~7ull;
    bool ok = true;
    if (r.we) {
      uint64_t window = ReadWindow(base, &ok);
      if (!ok) {
        resp.fault = true;
        return resp;
      }
      for (unsigned idx = 0; idx < 8; idx++) {
        if (((r.wstrb >> idx) & 1u) != 0u) {
          window = (window & ~(0xffull << (8 * idx))) |
                   (((r.wdata >> (8 * idx)) & 0xffull) << (8 * idx));
        }
      }
      const AccessStatus st = mem_->Write(base, 8, window);
      resp.fault = (st != AccessStatus::kOk && st != AccessStatus::kDeviceError);
    } else {
      resp.rdata = ReadWindow(base, &ok);
      if (!ok) resp.fault = true;
    }
    return resp;
  }

  MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
  uint64_t accepted_ = 0;
};

struct RunCfg {
  bool cache_en = false;
  bool fe_opt = false;
  bool fe_bpu = false;
  bool fe_fbuf = false;
  int  fab_dyn = -1;
  bool b1 = false;
  bool b2 = false;
  bool b3 = false;
  bool b4 = false;
  int dmem_lat = 8;
  int imem_lat = 1;
};

struct BenchOutcome {
  std::string elf_path;
  std::string kind = "unknown";
  bool finished = false;
  bool tohost_ok = false;
  uint64_t tohost_val = 0;
  bool functional_ok = false;
  std::string functional_note;

  uint64_t total_cycles = 0;
  uint64_t total_instret = 0;
  uint64_t commit_ctr = 0;
  uint64_t cycle_ctr = 0;
  uint64_t redirect_ctr = 0;
  uint64_t retired_branches = 0;
  uint64_t retired_jal = 0;
  uint64_t retired_jalr = 0;
  uint64_t traps = 0;

  uint64_t timed_cycles = 0;
  uint64_t timed_instret = 0;
  uint64_t timed_iters = 0;
  double ipc_timed = 0.0;
  double cpi_timed = 0.0;
  double ipc_total = 0.0;
  double cpi_total = 0.0;
  double coremark_per_mhz = 0.0;
  double dmips_per_mhz = 0.0;

  uint64_t imem_beats = 0;
  uint64_t dmem_beats = 0;
  uint64_t ram_txn = 0;
  uint64_t dev_txn = 0;
  uint64_t tlb_hit = 0;
  uint64_t tlb_miss = 0;
  uint64_t tlb_walk = 0;
  uint64_t vec_macros = 0;
  uint64_t vec_elems = 0;
  uint64_t vec_vlenb = 0;

  uint64_t lq_mismatch = 0;
  uint64_t squash_nc = 0;
  uint64_t squash_under = 0;
  uint64_t journal_ovf = 0;

  uint32_t lt_l = 0, lt_t = 0, rc_hit = 0, rc_miss = 0, fusion_pkt = 0;
  uint32_t mpp_issued = 0, mpp_drop = 0, tok_hit = 0, tok_fb = 0;
  uint32_t l0_hit = 0, l0_inv = 0, shadow_pf = 0, vrep_comp = 0, bctrl_mode = 0;
  uint32_t bctrl_nonzero_samples = 0;

  uint64_t fe_br_total = 0;
  uint64_t fe_br_mispred = 0;
  uint64_t fe_fbuf_hit = 0;
  uint64_t fe_fbuf_miss = 0;
  uint64_t fe_dual_push = 0;
  uint64_t fe_empty_cyc = 0;
  double fe_br_acc_pct = 0.0;
  double fe_mpki = 0.0;
  double fe_fbuf_hit_rate = 0.0;

  uint64_t sig[4] = {0, 0, 0, 0};
  uint64_t trap_mcause = 0, trap_mepc = 0, trap_mtval = 0;
  std::string console;
  RunCfg cfg;
};

uint64_t ReadU64(MemoryModel* mem, uint64_t addr) {
  uint64_t v = 0;
  if (mem->Read(addr, 8, &v) != AccessStatus::kOk) return 0;
  return v;
}

std::string ReadConsole(MemoryModel* mem) {
  uint64_t len = ReadU64(mem, kConsoleLenAddr);
  if (len > kConsoleMaxCap) len = kConsoleMaxCap;
  std::string out;
  out.reserve(size_t(len));
  for (uint64_t i = 0; i < len; ++i) {
    uint64_t b = 0;
    if (mem->Read(kConsoleBufAddr + i, 1, &b) != AccessStatus::kOk) break;
    if (b == 0) break;
    out.push_back(char(b & 0xffu));
  }
  return out;
}

class BenchRunner {
 public:
  explicit BenchRunner(Vmosaic_unconv_core_tb* dut) : dut_(dut) {}

  BenchOutcome Run(const std::string& elf_path, const RunCfg& cfg,
                   uint64_t max_cycles) {
    BenchOutcome out;
    out.elf_path = elf_path;
    out.cfg = cfg;

    mosaic::Image img;
    std::string detail;
    const mosaic::LoadStatus st = mosaic::LoadElf(elf_path, &img, &detail);
    if (st != mosaic::LoadStatus::kOk) {
      Fail("LoadElf(" + elf_path + ")",
           std::string(mosaic::LoadStatusName(st)) + ": " + detail);
    }

    uint64_t park_pc = 0;
    bool has_park = false;
    if (const mosaic::Symbol* sym = img.FindSymbol("_bench_park")) {
      park_pc = sym->value;
      has_park = true;
    }

    MemoryModel mem;
    if (!mem.LoadImage(img, &detail)) {
      Fail("LoadImage(" + elf_path + ")", detail);
    }

    Bus imem(&mem, cfg.imem_lat);
    Bus dmem(&mem, cfg.dmem_lat);
    imem.Reset();
    dmem.Reset();

    cycles_ = 0;
    last_commit_ = 0;
    last_progress_ = 0;
    total_instret_ = 0;
    retired_branches_ = 0;
    retired_jal_ = 0;
    retired_jalr_ = 0;
    traps_ = 0;
    park_seen_ = false;
    bctrl_nonzero_samples_ = 0;
    lq_mismatch_ = squash_nc_ = squash_under_ = journal_ovf_ = 0;
    has_park_ = has_park;
    park_pc_ = park_pc;

    dut_->clk = 0;
    dut_->rst = 1;
    ApplyStaticInputs(cfg);
    dut_->eval();
    for (int i = 0; i < kResetCycles; ++i) Cycle(&imem, &dmem, cfg, true);

    bool finished = false;
    for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
      Cycle(&imem, &dmem, cfg, false);
      if (mem.finished()) {
        finished = true;
        break;
      }
      if (cycles_ - last_progress_ > kStallCycles) break;
    }
    const uint64_t active_cycles = cycles_;

    const int drain = cfg.cache_en ? kDrainCyclesCached : kDrainCyclesUncached;
    for (int d = 0; d < drain; ++d) Cycle(&imem, &dmem, cfg, false);

    out.finished = finished;
    out.tohost_val = mem.exit_code();
    out.tohost_ok = finished && (mem.exit_code() == 1ULL);
    out.total_cycles = active_cycles;
    out.total_instret = total_instret_;
    out.commit_ctr = dut_->o_commit_ctr_o;
    out.cycle_ctr = dut_->o_cycle_ctr_o;
    out.redirect_ctr = dut_->o_redirect_ctr_o;
    out.retired_branches = retired_branches_;
    out.retired_jal = retired_jal_;
    out.retired_jalr = retired_jalr_;
    out.traps = traps_;

    out.imem_beats = imem.accepted();
    out.dmem_beats = dmem.accepted();
    out.ram_txn = dut_->o_mem_ram_txn_o;
    out.dev_txn = dut_->o_mem_dev_txn_o;
    out.tlb_hit = dut_->o_tlb_hit_ctr_o;
    out.tlb_miss = dut_->o_tlb_miss_ctr_o;
    out.tlb_walk = dut_->o_tlb_walk_ctr_o;
    out.vec_macros = dut_->o_vec_macro_ctr_o;
    out.vec_elems = dut_->o_vec_elem_ctr_o;
    out.vec_vlenb = dut_->o_vec_vlenb_o;

    out.lq_mismatch = lq_mismatch_;
    out.squash_nc = squash_nc_;
    out.squash_under = squash_under_;
    out.journal_ovf = journal_ovf_;

    out.lt_l = dut_->o_unconv_lt_l_cnt_o;
    out.lt_t = dut_->o_unconv_lt_t_cnt_o;
    out.rc_hit = dut_->o_unconv_rc_hit_cnt_o;
    out.rc_miss = dut_->o_unconv_rc_miss_cnt_o;
    out.fusion_pkt = dut_->o_unconv_fusion_pkt_cnt_o;
    out.mpp_issued = dut_->o_unconv_mpp_issued_cnt_o;
    out.mpp_drop = dut_->o_unconv_mpp_drop_cnt_o;
    out.tok_hit = dut_->o_unconv_tok_val_hit_cnt_o;
    out.tok_fb = dut_->o_unconv_tok_fallback_cnt_o;
    out.l0_hit = dut_->o_unconv_l0_hit_cnt_o;
    out.l0_inv = dut_->o_unconv_l0_inv_cnt_o;
    out.shadow_pf = dut_->o_unconv_shadow_pf_cnt_o;
    out.vrep_comp = dut_->o_unconv_vrep_comp_cnt_o;
    out.bctrl_mode = dut_->o_unconv_bctrl_mode_o;
    out.bctrl_nonzero_samples = bctrl_nonzero_samples_;

    out.fe_br_total = dut_->o_fe_br_total_ctr_o;
    out.fe_br_mispred = dut_->o_fe_br_mispred_ctr_o;
    out.fe_fbuf_hit = dut_->o_fe_fbuf_hit_ctr_o;
    out.fe_fbuf_miss = dut_->o_fe_fbuf_miss_ctr_o;
    out.fe_dual_push = dut_->o_fe_dual_push_ctr_o;
    out.fe_empty_cyc = dut_->o_fe_empty_cyc_ctr_o;

    std::vector<uint64_t> sig_words;
    if (mem.ReadSignature(&sig_words) && sig_words.size() == 4) {
      for (size_t i = 0; i < 4; ++i) out.sig[i] = sig_words[i];
    }
    out.trap_mcause = ReadU64(&mem, kTrapMcauseAddr);
    out.trap_mepc = ReadU64(&mem, kTrapMepcAddr);
    out.trap_mtval = ReadU64(&mem, kTrapMtvalAddr);
    out.timed_cycles = ReadU64(&mem, kTelemCyclesAddr);
    out.timed_instret = ReadU64(&mem, kTelemInstretAddr);
    out.timed_iters = ReadU64(&mem, kTelemItersAddr);
    out.console = ReadConsole(&mem);

    const uint64_t eff_cyc = out.timed_cycles ? out.timed_cycles : out.total_cycles;
    const uint64_t eff_ins = out.timed_instret ? out.timed_instret : out.total_instret;
    if (eff_cyc > 0 && eff_ins > 0) {
      out.ipc_timed = double(eff_ins) / double(eff_cyc);
      out.cpi_timed = double(eff_cyc) / double(eff_ins);
    }
    if (out.total_cycles > 0 && out.total_instret > 0) {
      out.ipc_total = double(out.total_instret) / double(out.total_cycles);
      out.cpi_total = double(out.total_cycles) / double(out.total_instret);
    }
    if (out.fe_br_total > 0) {
      const uint64_t correct =
          (out.fe_br_total > out.fe_br_mispred) ? (out.fe_br_total - out.fe_br_mispred) : 0ULL;
      out.fe_br_acc_pct = 100.0 * double(correct) / double(out.fe_br_total);
    }
    if (eff_ins > 0) {
      out.fe_mpki = 1000.0 * double(out.fe_br_mispred) / double(eff_ins);
    }
    const uint64_t fbuf_total = out.fe_fbuf_hit + out.fe_fbuf_miss;
    if (fbuf_total > 0) {
      out.fe_fbuf_hit_rate = 100.0 * double(out.fe_fbuf_hit) / double(fbuf_total);
    }

    ValidateBenchmark(&out);
    return out;
  }

 private:
  void ValidateBenchmark(BenchOutcome* out) {
    if (!out->finished) {
      out->functional_ok = false;
      out->functional_note = "did not reach tohost (cycles=" + Dec(out->total_cycles) +
                             ", commit=" + Dec(out->commit_ctr) + ")";
      return;
    }
    if (!out->tohost_ok) {
      out->functional_ok = false;
      out->functional_note = "tohost=" + Hex64(out->tohost_val) +
                             " mcause=" + Hex64(out->trap_mcause) +
                             " mepc=" + Hex64(out->trap_mepc) +
                             " mtval=" + Hex64(out->trap_mtval);
      return;
    }

    const uint32_t tag = uint32_t(out->sig[0] >> 32);
    if (tag == 0x434f5245u) {  // "CORE"
      const uint16_t seedcrc = uint16_t((out->sig[1] >> 48) & 0xffffu);
      const uint16_t crclist = uint16_t((out->sig[1] >> 32) & 0xffffu);
      const uint16_t crcmat  = uint16_t((out->sig[1] >> 16) & 0xffffu);
      const uint16_t crcst   = uint16_t(out->sig[1] & 0xffffu);
      const uint32_t errs    = uint32_t(out->sig[0] & 0xffffffffu);
      const uint32_t iters   = uint32_t(out->sig[2] & 0xffffffffu);

      bool crc_ok = false;
      if (seedcrc == 0xe9f5u) {
        out->kind = "coremark_perf";
        crc_ok = (crclist == 0xe714u && crcmat == 0x1fd7u && crcst == 0x8e3au);
      } else if (seedcrc == 0x18f2u) {
        out->kind = "coremark_val";
        crc_ok = (crclist == 0xe3c1u && crcmat == 0x0747u && crcst == 0x8d84u);
      } else {
        out->kind = "coremark_unknown";
      }
      const bool stamp_ok =
          (out->sig[3] == kStampCoremark) &&
          (out->console.find("COREMARK_PASS_STAMP=0x434f52454d41524b") != std::string::npos);
      out->functional_ok = (errs == 0u) && crc_ok && stamp_ok;
      if (out->timed_cycles > 0 && iters > 0) {
        out->coremark_per_mhz = (1000000.0 * double(iters)) / double(out->timed_cycles);
      }
      std::ostringstream note;
      note << "seedcrc=0x" << std::hex << std::setw(4) << std::setfill('0') << seedcrc
           << " crclist=0x" << std::setw(4) << crclist
           << " crcmatrix=0x" << std::setw(4) << crcmat
           << " crcstate=0x" << std::setw(4) << crcst
           << std::dec << " iters=" << iters;
      out->functional_note = note.str();
      return;
    }

    if (tag == 0x44485259u) {  // "DHRY"
      out->kind = "dhrystone";
      const uint16_t checks = uint16_t((out->sig[0] >> 16) & 0xffffu);
      const uint16_t failed = uint16_t(out->sig[0] & 0xffffu);
      const uint32_t runs   = uint32_t(out->sig[2] >> 32);
      const bool stamp_ok =
          (out->sig[3] == kStampDhrystone) &&
          (out->console.find("DHRYSTONE_FUNCTIONAL_PASS checks=23") != std::string::npos);
      out->functional_ok = (checks == 23u) && (failed == 0u) && stamp_ok;
      if (out->timed_cycles > 0 && runs > 0) {
        out->dmips_per_mhz =
            ((1000000.0 * double(runs)) / double(out->timed_cycles)) / 1757.0;
      }
      out->functional_note =
          "checks=" + Dec(checks) + " runs=" + Dec(runs) + " sig1=" + Hex64(out->sig[1]);
      return;
    }

    if (tag == 0x46505643u) {  // "FPVC"
      out->kind = "fp_vec_bench";
      const uint16_t passed = uint16_t((out->sig[0] >> 16) & 0xffffu);
      const uint16_t failed = uint16_t(out->sig[0] & 0xffffu);
      const bool stamp_ok =
          (out->sig[3] == kStampFpVec) &&
          (out->sig[1] == 0x79706656cbb33240ULL) &&
          (out->sig[2] == 0x000000050000001fULL) &&
          (out->console.find("FP_VEC_PASS kernels=5/5") != std::string::npos);
      out->functional_ok = (passed == 5u) && (failed == 0u) && stamp_ok;
      out->functional_note = "kernels=" + Dec(passed) + "/5 comb=" + Hex64(out->sig[1]);
      return;
    }

    if (tag == 0x47535452u) {  // "GSTR"
      out->kind = "general_stress";
      const uint16_t passed = uint16_t((out->sig[0] >> 16) & 0xffffu);
      const uint16_t failed = uint16_t(out->sig[0] & 0xffffu);
      const bool stamp_ok =
          (out->sig[3] == kStampGeneral) &&
          (out->sig[1] != 0ULL) &&
          (out->sig[2] == 0x000000060000003fULL) &&
          (out->console.find("GENERAL_STRESS_PASS kernels=6/6") != std::string::npos);
      out->functional_ok = (passed == 6u) && (failed == 0u) && stamp_ok;
      out->functional_note = "kernels=" + Dec(passed) + "/6 comb=" + Hex64(out->sig[1]);
      return;
    }

    out->functional_ok = false;
    out->functional_note = "unrecognized .signature[0]=" + Hex64(out->sig[0]);
  }

  void ApplyStaticInputs(const RunCfg& cfg) {
    dut_->fab_dyn_i = (cfg.fab_dyn >= 0) ? (cfg.fab_dyn != 0) : (cfg.fe_opt ? 1 : 0);
    dut_->fab_sched_mode_i = 0;
    dut_->cache_en_i = cfg.cache_en ? 1 : 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 1;
    dut_->loc_snoop_all_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->vec_coalesce_dis_i = 0;
    dut_->unconv_lt_en_i = cfg.b1 ? 1 : 0;
    dut_->unconv_mpp_en_i = cfg.b2 ? 1 : 0;
    dut_->unconv_shadow_en_i = cfg.b3 ? 1 : 0;
    dut_->unconv_vrep_en_i = cfg.b4 ? 1 : 0;
    dut_->unconv_bctrl_en_i = cfg.b4 ? 1 : 0;
    dut_->unconv_spec_off_i = (cfg.b2 || cfg.b3 || cfg.b4) ? 0 : 1;
    dut_->fe_bpu_en_i = cfg.fe_bpu ? 1 : 0;
    dut_->fe_fast_fetch_en_i = cfg.fe_fbuf ? 1 : 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;
  }

  void Observe() {
    const uint32_t ret_w = dut_->o_geom_retire_width_o;
    const uint32_t mask = (ret_w >= 32) ? 0xffffffffu : ((1u << ret_w) - 1u);
    const uint32_t valid = uint32_t(dut_->ev_valid_o) & mask;
    for (uint32_t lane = 0; lane < ret_w && lane < 32; ++lane) {
      if ((valid & (1u << lane)) == 0u) continue;
      const uint64_t pc = PayloadLane64(dut_->ev_pc_o, lane);
      if (has_park_ && pc == park_pc_) {
        park_seen_ = true;
      }
      if (park_seen_) continue;
      ++total_instret_;
      if (mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0) {
        ++traps_;
      } else {
        const uint32_t insn = uint32_t(mosaic::PackedField(dut_->ev_insn_o, lane, 32));
        const uint32_t len = uint32_t(mosaic::PackedField(dut_->ev_len_o, lane, 3));
        if (len == 4u) {
          const uint32_t opcode = insn & 0x7fu;
          if (opcode == 0x63u) ++retired_branches_;
          else if (opcode == 0x6fu) ++retired_jal_;
          else if (opcode == 0x67u) ++retired_jalr_;
        } else if (len == 2u) {
          const uint32_t q = insn & 3u;
          const uint32_t f3 = (insn >> 13) & 7u;
          if (q == 1u && (f3 == 6u || f3 == 7u)) ++retired_branches_;  // c.beqz / c.bnez
          else if (q == 1u && (f3 == 1u || f3 == 5u)) ++retired_jal_;  // c.jal / c.j
          else if (q == 2u && f3 == 4u && (insn & 0x7fu) == 2u) ++retired_jalr_;  // c.jr / c.jalr
        }
      }
    }
    if (dut_->o_mem_lq_query_mismatch_o != 0) ++lq_mismatch_;
    if (dut_->o_squash_nc_o != 0) ++squash_nc_;
    if (dut_->o_squash_under_o != 0) ++squash_under_;
    if (dut_->o_journal_ovf_o != 0) ++journal_ovf_;
    if (dut_->o_unconv_bctrl_mode_o != 0) ++bctrl_nonzero_samples_;
    if (dut_->o_commit_ctr_o != last_commit_) {
      last_commit_ = dut_->o_commit_ctr_o;
      last_progress_ = cycles_;
    }
  }

  void Cycle(Bus* imem, Bus* dmem, const RunCfg& cfg, bool rst) {
    dut_->rst = rst ? 1 : 0;
    ApplyStaticInputs(cfg);

    dut_->imem_req_ready_i = 1;
    if (imem->HasRsp()) {
      const Rsp& r = imem->Current();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = r.rdata;
      dut_->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = r.len;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }

    dut_->dmem_req_ready_i = 1;
    if (dmem->HasRsp()) {
      const Rsp& r = dmem->Current();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    dut_->eval();
    if (!rst) Observe();

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      Bus::Req r;
      r.addr = dut_->imem_req_addr_o;
      r.size = dut_->imem_req_size_o;
      r.inst = true;
      r.id = dut_->imem_req_id_o;
      r.epoch = dut_->imem_req_epoch_o;
      imem->Accept(r);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem->Pop();
    }
    imem->Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = uint8_t(dut_->dmem_req_wstrb_o);
      r.wdata = dut_->dmem_req_wdata_o;
      dmem->Accept(r);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem->Pop();
    }
    dmem->Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;
  }

  Vmosaic_unconv_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  uint64_t cycles_ = 0;
  uint32_t last_commit_ = 0;
  uint64_t last_progress_ = 0;
  uint64_t total_instret_ = 0;
  uint64_t retired_branches_ = 0;
  uint64_t retired_jal_ = 0;
  uint64_t retired_jalr_ = 0;
  uint64_t traps_ = 0;
  bool has_park_ = false;
  uint64_t park_pc_ = 0;
  bool park_seen_ = false;
  uint32_t bctrl_nonzero_samples_ = 0;
  uint64_t lq_mismatch_ = 0, squash_nc_ = 0, squash_under_ = 0, journal_ovf_ = 0;
};

std::string OutcomeToJson(const BenchOutcome& o, bool include_console) {
  std::ostringstream os;
  os << std::fixed << std::setprecision(6);
  os << "{\n";
  os << "  \"profile\": \"" << MOSAIC_PROFILE_NAME << "\",\n";
  os << "  \"elf\": \"" << JsonEscape(o.elf_path) << "\",\n";
  os << "  \"kind\": \"" << JsonEscape(o.kind) << "\",\n";
  os << "  \"finished\": " << (o.finished ? "true" : "false") << ",\n";
  os << "  \"tohost_ok\": " << (o.tohost_ok ? "true" : "false") << ",\n";
  os << "  \"tohost_val\": \"" << Hex64(o.tohost_val) << "\",\n";
  os << "  \"functional_ok\": " << (o.functional_ok ? "true" : "false") << ",\n";
  os << "  \"functional_note\": \"" << JsonEscape(o.functional_note) << "\",\n";
  os << "  \"config\": {\n";
  os << "    \"cache\": " << (o.cfg.cache_en ? 1 : 0) << ",\n";
  os << "    \"fe_opt\": " << (o.cfg.fe_opt ? 1 : 0) << ",\n";
  os << "    \"fe_bpu\": " << (o.cfg.fe_bpu ? 1 : 0) << ",\n";
  os << "    \"fe_fbuf\": " << (o.cfg.fe_fbuf ? 1 : 0) << ",\n";
  os << "    \"b1\": " << (o.cfg.b1 ? 1 : 0) << ",\n";
  os << "    \"b2\": " << (o.cfg.b2 ? 1 : 0) << ",\n";
  os << "    \"b3\": " << (o.cfg.b3 ? 1 : 0) << ",\n";
  os << "    \"b4\": " << (o.cfg.b4 ? 1 : 0) << ",\n";
  os << "    \"imem_lat\": " << o.cfg.imem_lat << ",\n";
  os << "    \"dmem_lat\": " << o.cfg.dmem_lat << "\n";
  os << "  },\n";
  os << "  \"counters\": {\n";
  os << "    \"total_cycles\": " << o.total_cycles << ",\n";
  os << "    \"total_instret\": " << o.total_instret << ",\n";
  os << "    \"commit_ctr\": " << o.commit_ctr << ",\n";
  os << "    \"cycle_ctr\": " << o.cycle_ctr << ",\n";
  os << "    \"timed_cycles\": " << o.timed_cycles << ",\n";
  os << "    \"timed_instret\": " << o.timed_instret << ",\n";
  os << "    \"timed_iters\": " << o.timed_iters << ",\n";
  os << "    \"ipc\": " << o.ipc_timed << ",\n";
  os << "    \"cpi\": " << o.cpi_timed << ",\n";
  os << "    \"total_ipc\": " << o.ipc_total << ",\n";
  os << "    \"total_cpi\": " << o.cpi_total << ",\n";
  os << "    \"coremark_per_mhz\": " << o.coremark_per_mhz << ",\n";
  os << "    \"dmips_per_mhz\": " << o.dmips_per_mhz << ",\n";
  os << "    \"redirect_ctr\": " << o.redirect_ctr << ",\n";
  os << "    \"retired_branches\": " << o.retired_branches << ",\n";
  os << "    \"retired_jal\": " << o.retired_jal << ",\n";
  os << "    \"retired_jalr\": " << o.retired_jalr << ",\n";
  os << "    \"traps\": " << o.traps << ",\n";
  os << "    \"imem_beats\": " << o.imem_beats << ",\n";
  os << "    \"dmem_beats\": " << o.dmem_beats << ",\n";
  os << "    \"ram_txn\": " << o.ram_txn << ",\n";
  os << "    \"dev_txn\": " << o.dev_txn << ",\n";
  os << "    \"tlb_hit\": " << o.tlb_hit << ",\n";
  os << "    \"tlb_miss\": " << o.tlb_miss << ",\n";
  os << "    \"tlb_walk\": " << o.tlb_walk << ",\n";
  os << "    \"vec_macros\": " << o.vec_macros << ",\n";
  os << "    \"vec_elems\": " << o.vec_elems << ",\n";
  os << "    \"vec_vlenb\": " << o.vec_vlenb << "\n";
  os << "  },\n";
  os << "  \"invariants\": {\n";
  os << "    \"lq_mismatch\": " << o.lq_mismatch << ",\n";
  os << "    \"squash_nc\": " << o.squash_nc << ",\n";
  os << "    \"squash_under\": " << o.squash_under << ",\n";
  os << "    \"journal_ovf\": " << o.journal_ovf << "\n";
  os << "  },\n";
  os << "  \"unconv\": {\n";
  os << "    \"lt_l\": " << o.lt_l << ", \"lt_t\": " << o.lt_t
     << ", \"rc_hit\": " << o.rc_hit << ", \"rc_miss\": " << o.rc_miss
     << ", \"fusion_pkt\": " << o.fusion_pkt
     << ", \"mpp_issued\": " << o.mpp_issued << ", \"mpp_drop\": " << o.mpp_drop
     << ", \"tok_hit\": " << o.tok_hit << ", \"tok_fb\": " << o.tok_fb
     << ", \"l0_hit\": " << o.l0_hit << ", \"l0_inv\": " << o.l0_inv
     << ", \"shadow_pf\": " << o.shadow_pf << ", \"vrep_comp\": " << o.vrep_comp
     << ", \"bctrl_mode\": " << o.bctrl_mode
     << ", \"bctrl_nonzero_samples\": " << o.bctrl_nonzero_samples << "\n";
  os << "  },\n";
  os << "  \"fe_telemetry\": {\n";
  os << "    \"br_total\": " << o.fe_br_total
     << ", \"br_mispred\": " << o.fe_br_mispred
     << ", \"br_acc_pct\": " << o.fe_br_acc_pct
     << ", \"mpki\": " << o.fe_mpki
     << ", \"fbuf_hit\": " << o.fe_fbuf_hit
     << ", \"fbuf_miss\": " << o.fe_fbuf_miss
     << ", \"fbuf_hit_rate\": " << o.fe_fbuf_hit_rate
     << ", \"dual_push\": " << o.fe_dual_push
     << ", \"empty_cyc\": " << o.fe_empty_cyc << "\n";
  os << "  },\n";
  os << "  \"signature\": [\"" << Hex64(o.sig[0]) << "\", \"" << Hex64(o.sig[1])
     << "\", \"" << Hex64(o.sig[2]) << "\", \"" << Hex64(o.sig[3]) << "\"]";
  if (include_console) {
    os << ",\n  \"console\": \"" << JsonEscape(o.console) << "\"";
  }
  os << "\n}";
  return os.str();
}

}  // namespace

int main(int argc, char** argv) {
  std::string elf_path;
  std::string json_out_path;
  bool smoke = false;
  bool has_case = false;
  bool cache_explicit = false;
  bool fe_explicit = false;
  RunCfg cfg;

  std::vector<char*> filtered_args;
  filtered_args.push_back(argv[0]);
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    auto need_val = [&](const std::string& flag) -> const char* {
      if (i + 1 >= argc) {
        std::fprintf(stderr, "missing argument for %s\n", flag.c_str());
        std::exit(mosaic::kExitUsage);
      }
      return argv[++i];
    };
    if (arg == "--elf") {
      elf_path = need_val(arg);
    } else if (arg == "--json-out") {
      json_out_path = need_val(arg);
    } else if (arg == "--smoke") {
      smoke = true;
    } else if (arg == "--cache") {
      if (!ParseBool01(need_val(arg), &cfg.cache_en)) {
        std::fprintf(stderr, "--cache expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
      cache_explicit = true;
    } else if (arg == "--fe-opt") {
      if (!ParseBool01(need_val(arg), &cfg.fe_opt)) {
        std::fprintf(stderr, "--fe-opt expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
      cfg.fe_bpu = cfg.fe_opt;
      cfg.fe_fbuf = cfg.fe_opt;
      fe_explicit = true;
    } else if (arg == "--fe-bpu") {
      if (!ParseBool01(need_val(arg), &cfg.fe_bpu)) {
        std::fprintf(stderr, "--fe-bpu expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
      cfg.fe_opt = (cfg.fe_bpu && cfg.fe_fbuf);
      fe_explicit = true;
    } else if (arg == "--fe-fbuf") {
      if (!ParseBool01(need_val(arg), &cfg.fe_fbuf)) {
        std::fprintf(stderr, "--fe-fbuf expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
      cfg.fe_opt = (cfg.fe_bpu && cfg.fe_fbuf);
      fe_explicit = true;
    } else if (arg == "--fab-dyn") {
      bool dyn_val = false;
      if (!ParseBool01(need_val(arg), &dyn_val)) {
        std::fprintf(stderr, "--fab-dyn expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
      cfg.fab_dyn = dyn_val ? 1 : 0;
    } else if (arg == "--b1") {
      if (!ParseBool01(need_val(arg), &cfg.b1)) {
        std::fprintf(stderr, "--b1 expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
    } else if (arg == "--b2") {
      if (!ParseBool01(need_val(arg), &cfg.b2)) {
        std::fprintf(stderr, "--b2 expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
    } else if (arg == "--b3") {
      if (!ParseBool01(need_val(arg), &cfg.b3)) {
        std::fprintf(stderr, "--b3 expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
    } else if (arg == "--b4") {
      if (!ParseBool01(need_val(arg), &cfg.b4)) {
        std::fprintf(stderr, "--b4 expects 0 or 1\n");
        return mosaic::kExitUsage;
      }
    } else if (arg == "--dmem-lat") {
      if (!ParseInt(need_val(arg), &cfg.dmem_lat) || cfg.dmem_lat < 1) {
        std::fprintf(stderr, "--dmem-lat expects integer >= 1\n");
        return mosaic::kExitUsage;
      }
    } else if (arg == "--imem-lat") {
      if (!ParseInt(need_val(arg), &cfg.imem_lat) || cfg.imem_lat < 1) {
        std::fprintf(stderr, "--imem-lat expects integer >= 1\n");
        return mosaic::kExitUsage;
      }
    } else {
      if (arg == "--case") has_case = true;
      filtered_args.push_back(argv[i]);
    }
  }

  static char kDefCaseFlag[] = "--case";
  static char kDefCaseName[] = "core.perf_benchmarks_smoke";
  if (!has_case) {
    filtered_args.push_back(kDefCaseFlag);
    filtered_args.push_back(kDefCaseName);
  }

  Options options;
  options.max_cycles = 10000000ULL;
  std::string err;
  if (!Options::Parse(int(filtered_args.size()), filtered_args.data(), &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  if (elf_path.empty() && !options.image.empty()) {
    elf_path = options.image;
  }
  if (elf_path.empty()) {
    smoke = true;
  }

  Verilated::commandArgs(int(filtered_args.size()), filtered_args.data());
  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_unconv_core_tb dut;

  bool all_ok = true;
  std::string summary;
  std::vector<BenchOutcome> outcomes;

  try {
    dut.clk = 0;
    dut.rst = 1;
    dut.eval();
    const bool is_rvc_profile = (MOSAIC_IALIGN == 16);
    const bool is_cached_profile = (MOSAIC_RAM_CACHEABLE != 0);

    std::vector<std::pair<std::string, RunCfg>> jobs;
    if (smoke) {
      if (!fe_explicit) {
        cfg.fe_opt = true;
        cfg.fe_bpu = true;
        cfg.fe_fbuf = true;
      }
      if (is_rvc_profile) {
        RunCfg rvc_cfg = cfg;
        RunCfg cached_cfg = cfg;
        if (!cache_explicit) {
          // Wave 1 (owner_dbl_q + 64B fetch buffer) fixes cached RVC cross-word
          // instruction fetch when fe_fast_fetch_en_i=1; fall back to uncached
          // RVC only when legacy fetch (fe_fbuf=0) is explicitly selected.
          rvc_cfg.cache_en = (cfg.fe_fbuf && is_cached_profile);
          cached_cfg.cache_en = is_cached_profile;
        }
        jobs.push_back({"tests/benchmarks/elf/dhrystone_rv64gc.elf", rvc_cfg});
        jobs.push_back({"tests/benchmarks/elf/coremark_perf_rv64gc.elf", rvc_cfg});
        jobs.push_back({"tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf", cached_cfg});
      } else {
        RunCfg p0_cfg = cfg;
        if (!cache_explicit) p0_cfg.cache_en = false;
        jobs.push_back({"tests/benchmarks/elf/dhrystone_rv64im.elf", p0_cfg});
        jobs.push_back({"tests/benchmarks/elf/coremark_perf_rv64im.elf", p0_cfg});
      }
    } else {
      jobs.push_back({elf_path, cfg});
    }

    BenchRunner runner(&dut);
    for (const auto& job : jobs) {
      BenchOutcome o = runner.Run(job.first, job.second, options.max_cycles);
      outcomes.push_back(o);

      const std::string tag = job.first;
      reporter.Check(o.finished, tag + " reached tohost");
      if (!o.tohost_ok) {
        reporter.Mismatch(tag + " tohost", "0x0000000000000001", Hex64(o.tohost_val));
      }
      reporter.Check(o.tohost_ok, tag + " tohost==1");
      if (!o.functional_ok) {
        reporter.Mismatch(tag + " check", "PASS", o.functional_note);
      }
      reporter.Check(o.functional_ok, tag + " functional verification (" + o.functional_note + ")");
      reporter.Check(o.lq_mismatch == 0 && o.squash_nc == 0 &&
                         o.squash_under == 0 && o.journal_ovf == 0,
                     tag + " microarchitectural invariants");

      std::printf(
          "[perf] %-46s ok=%d total_cyc=%llu timed_cyc=%llu timed_ins=%llu "
          "IPC=%.4f CPI=%.4f CM/MHz=%.4f DMIPS/MHz=%.4f note=\"%s\"\n",
          o.elf_path.c_str(), o.functional_ok ? 1 : 0,
          static_cast<unsigned long long>(o.total_cycles),
          static_cast<unsigned long long>(o.timed_cycles),
          static_cast<unsigned long long>(o.timed_instret),
          o.ipc_timed, o.cpi_timed, o.coremark_per_mhz, o.dmips_per_mhz,
          o.functional_note.c_str());
    }

    std::ostringstream json_doc;
    if (outcomes.size() == 1) {
      json_doc << OutcomeToJson(outcomes[0], true) << "\n";
    } else {
      json_doc << "{\n  \"profile\": \"" << MOSAIC_PROFILE_NAME << "\",\n  \"runs\": [\n";
      for (size_t idx = 0; idx < outcomes.size(); ++idx) {
        if (idx > 0) json_doc << ",\n";
        json_doc << OutcomeToJson(outcomes[idx], false);
      }
      json_doc << "\n  ]\n}\n";
    }
    const std::string json_str = json_doc.str();
    std::printf("--- PERF_JSON_BEGIN ---\n%s--- PERF_JSON_END ---\n", json_str.c_str());

    if (!json_out_path.empty()) {
      std::ofstream out(json_out_path);
      if (!out.is_open()) {
        Fail("io", "failed writing --json-out to " + json_out_path);
      }
      out << json_str;
    }

    all_ok = (reporter.failures() == 0);
    std::ostringstream sum;
    sum << "profile=" << MOSAIC_PROFILE_NAME << " runs=" << outcomes.size();
    for (const auto& o : outcomes) {
      sum << " [" << o.kind << ":cyc=" << o.timed_cycles << ",ins=" << o.timed_instret
          << ",ipc=" << std::fixed << std::setprecision(3) << o.ipc_timed << "]";
    }
    summary = sum.str();
  } catch (const std::exception& e) {
    all_ok = false;
    summary = std::string("perf benchmark error: ") + e.what();
    reporter.Check(false, summary);
  }

  dut.final();
  return reporter.Finish(all_ok ? "PASS" : "FAIL", summary);
}
