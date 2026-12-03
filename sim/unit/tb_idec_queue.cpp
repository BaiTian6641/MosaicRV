// Independent FIFO consumer model for scalar widths 1, 2, 3 and 4.
#include "sim_common.h"
#include "verilated.h"
#include "Vmosaic_idec_queue_tb.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <utility>
#include <type_traits>
#include <vector>

namespace {
using Ctl = std::remove_reference_t<decltype(
    std::declval<Vmosaic_idec_queue_tb>().push_ctl[0][0])>;
constexpr unsigned kWidths[] = {1, 2, 2, 3, 4};
constexpr unsigned kDepths[] = {8, 8, 32, 8, 8};
struct Lane {
  uint64_t pc;
  uint32_t bits;
  uint8_t len;
  Ctl ctl{};
};
struct Model {
  std::deque<Lane> fifo;
  bool compressed = true;
  std::vector<Lane> offer;
  uint64_t next_pc = 0xffa;
  uint64_t accepted = 0, emitted = 0, discarded = 0;
  bool full = false, partial = false, wide_pop = false;
  bool refused = false, resumed = false, held = false, purged = false;
};
class Bench {
 public:
  Bench(Vmosaic_idec_queue_tb& top, mosaic::Reporter& rep,
        const mosaic::Options& opt)
      : top_(top), rep_(rep), rng_(opt.seed), limit_(opt.max_cycles) {
    top_.eval();
    const unsigned rem = unsigned(top_.ctl_bits) % 32u;
    ctl_top_mask_ = rem ? ((1u << rem) - 1u) : 0xffffffffu;
  }

  void Offer(unsigned i, unsigned n) {
    auto& m = models_[i];
    if (!m.offer.empty()) return;
    for (unsigned k = 0; k < n; ++k) {
      Lane l{};
      l.pc = m.next_pc;
      l.len = m.compressed ? 2 : 4;
      m.compressed = !m.compressed;
      m.next_pc += l.len;
      l.bits = l.len == 2 ? uint32_t(rng_.Next()) & 0xffffu
                          : uint32_t(rng_.Next());
      for (size_t w = 0; w < Ctl::Words; ++w) l.ctl[w] = rng_.Next();
      // Dynamically mask to exact $bits(mosaic_pkg::decode_ctl_t) width.
      l.ctl[Ctl::Words - 1] &= ctl_top_mask_;
      m.offer.push_back(l);
    }
  }

  void Check(bool ok, const std::string& field) {
    ++checks;
    if (ok) return;
    if (!failures++) rep_.Mismatch(field + " cycle " + std::to_string(cycles),
                                  "holds", "violated");
  }

  void Step(bool push, unsigned pop, bool purge = false, bool hold = false,
            bool reset = false, bool fill = false) {
    if (cycles >= limit_) {
      Check(false, "cycle limit");
      return;
    }
    top_.rst = reset;
    for (unsigned i = 0; i < 5; ++i) {
      auto& m = models_[i];
      if (push) {
        const unsigned room = kDepths[i] - m.fifo.size();
        Offer(i, fill && room ? std::min(kWidths[i], room) : kWidths[i]);
      }
      top_.push_valid[i] = push;
      top_.push_count[i] = m.offer.size();
      top_.pop_count[i] = std::min(pop, kWidths[i]);
      top_.purge[i] = purge;
      top_.hold[i] = hold;
      for (unsigned k = 0; k < kWidths[i]; ++k) {
        const Lane l = k < m.offer.size() ? m.offer[k] : Lane{};
        top_.push_pc[i][k] = l.pc;
        top_.push_len[i][k] = l.len;
        top_.push_bits[i][k] = l.bits;
        top_.push_ctl[i][k] = l.ctl;
      }
    }
    top_.clk = 0;
    top_.eval();
    for (unsigned i = 0; i < 5; ++i) {
      auto& m = models_[i];
      const std::string name = "queue" + std::to_string(i) + ".";
      const unsigned n = std::min<size_t>(top_.pop_count[i], m.fifo.size());
      const bool ready = m.offer.size() <= kDepths[i] - (m.fifo.size() - n);
      Check(top_.push_ready[i] == ready, name + "whole group readiness");
      Check(top_.count[i] == m.fifo.size(), name + "occupancy");
      Check(bool(top_.full[i]) == (m.fifo.size() == kDepths[i]), name + "full");
      for (unsigned k = 0; k < kWidths[i]; ++k) {
        Check(bool(top_.out_valid[i][k]) == (k < m.fifo.size()),
              name + "stale slot gating");
        if (k >= m.fifo.size()) continue;
        const auto& l = m.fifo[k];
        Check(top_.out_pc[i][k] == l.pc && top_.out_len[i][k] == l.len &&
                  top_.out_bits[i][k] == l.bits && top_.out_ctl[i][k] == l.ctl,
              name + "ordered instruction payload lane " + std::to_string(k));
      }
      m.full |= m.fifo.size() == kDepths[i];
      if (reset || purge) {
        m.discarded += m.fifo.size();
        m.fifo.clear();
        m.offer.clear();
        m.purged |= purge;
      } else if (hold) {
        m.held = true;
      } else {
        m.partial |= n > 0 && n < kWidths[i] && m.fifo.size() > n;
        m.wide_pop |= n == kWidths[i];
        for (unsigned k = 0; k < n; ++k) m.fifo.pop_front();
        m.emitted += n;
        if (push && !ready) m.refused = true;
        if (push && ready) {
          m.resumed |= m.refused;
          for (const auto& l : m.offer) m.fifo.push_back(l);
          m.accepted += m.offer.size();
          m.offer.clear();
        }
      }
      Check(m.accepted == m.emitted + m.discarded + m.fifo.size(),
            name + "instruction conservation");
    }
    top_.clk = 1;
    top_.eval();
    top_.clk = 0;
    top_.eval();
    ++cycles;
  }

  void Fill() {
    for (unsigned k = 0; k < 40; ++k) Step(true, 0, false, false, false, true);
  }
  void Drain() {
    for (unsigned k = 0; k < 40; ++k) Step(false, 4);
    Step(false, 0);
    for (unsigned i = 0; i < 5; ++i)
      Check(top_.count[i] == 0, "drained queue " + std::to_string(i));
  }
  void Run() {
    Step(false, 0, false, false, true);
    Step(false, 0);
    Fill();
    // A full queue refuses an atomic group until the entire group fits.
    Step(true, 0);
    Step(true, 4);
    // Partial prefix consumption leaves the mixed-length tail at the head.
    Step(false, 1);
    Step(false, 2);
    Step(false, 3);
    for (unsigned k = 0; k < 8; ++k) Step(true, 4, false, true);
    // Purge must beat both hold and an offered push/pop.
    Step(true, 4, true, true);
    Step(false, 0);
    Fill();
    Drain();
    for (unsigned k = 0; k < 2600 && cycles < limit_; ++k) {
      const bool reset = k % 350 == 349;
      Step(rng_.Chance(60), rng_.Below(5), rng_.Chance(3), rng_.Chance(6), reset);
    }
    Drain();
    for (unsigned i = 0; i < 5; ++i) {
      const auto& m = models_[i];
      Check(m.full && m.wide_pop && m.refused && m.resumed && m.held && m.purged,
            "queue " + std::to_string(i) + " behavioral coverage");
      if (kWidths[i] > 1) Check(m.partial, "partial prefix coverage");
    }
  }
  uint64_t cycles = 0, failures = 0, checks = 0;
 private:
  Vmosaic_idec_queue_tb& top_;
  mosaic::Reporter& rep_;
  mosaic::Rng rng_;
  uint64_t limit_;
  uint32_t ctl_top_mask_ = 0xffffffffu;
  std::array<Model, 5> models_;
};
}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &opt, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(opt, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_idec_queue_tb top;
  Bench bench(top, rep, opt);
  bench.Run();
  top.final();
  return rep.Finish(bench.failures ? "FAIL" : "PASS",
                    std::to_string(bench.checks) + " checks over " +
                        std::to_string(bench.cycles) + " cycles");
}
