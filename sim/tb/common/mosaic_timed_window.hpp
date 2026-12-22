// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/common/mosaic_timed_window.hpp -- Standardized Exact mcycle-Edge Timed-Window
// Probe for MosaicRV Legacy TMA (28 counters), Orthogonal Diagnostic PMU
// (24 counters), and Pod TMA (8 counters).
//
// Methodology (Wave 27 P1-PMU-01, standardized from w26_width_review):
//   * Samples hardware PMU flat buses immediately before each successful
//     mcycle (CSR 0xB00) read writeback.
//   * Extracts the unique pair of mcycle-read edges whose mcycle delta matches
//     the benchmark's reported timed-kernel cycle count (`expected_cycles`).
//   * Enforces exact Top-Down slot conservation and orthogonal PMU invariants:
//       - alloc_slots + flush_slots + fe_bound_slots + be_bound_slots == total_slots
//       - total_slots == eff_width * active_cycles
//       - eff_blk_{rob,sq,st_fifo,lq,mshr} <= phys_{rob,sq,st_fifo,lq,mshr_bank}_full
//       - phys_mshr_all_full <= phys_mshr_bank_full
//       - cmt_blk_{store_drain + load_miss + other} <= active_cycles
// ============================================================================
#pragma once

#include <array>
#include <cstdint>
#include <iomanip>
#include <ostream>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

namespace mosaic {

constexpr int kTmaCoreCount = 28;
constexpr int kTmaDiagCount = 24;
constexpr int kTmaPodCount  = 8;

template <typename T>
inline uint32_t ReadFlatWord32(const T& port, int idx) {
  if constexpr (std::is_integral_v<T>) {
    return static_cast<uint32_t>(
        (static_cast<uint64_t>(port) >> (32 * idx)) & 0xFFFFFFFFull);
  } else {
    return static_cast<uint32_t>(port[idx]);
  }
}

struct TmaCoreCounters {
  std::array<uint32_t, kTmaCoreCount> raw{};

  template <typename PortT>
  static TmaCoreCounters Capture(const PortT& flat_port) {
    TmaCoreCounters c;
    for (int i = 0; i < kTmaCoreCount; ++i) {
      c.raw[i] = ReadFlatWord32(flat_port, i);
    }
    return c;
  }

  static TmaCoreCounters Delta(const TmaCoreCounters& start,
                               const TmaCoreCounters& end) {
    TmaCoreCounters d;
    for (int i = 0; i < kTmaCoreCount; ++i) {
      if (i == 1) {
        // Index 1 is live effective width snapshot, not a monotonic counter.
        d.raw[i] = end.raw[i];
      } else {
        d.raw[i] = static_cast<uint32_t>(end.raw[i] - start.raw[i]);
      }
    }
    return d;
  }

  uint32_t active_cycles()       const { return raw[0]; }
  uint32_t eff_width()           const { return raw[1]; }
  uint32_t total_slots()         const { return raw[2]; }
  uint32_t alloc_slots()         const { return raw[3]; }
  uint32_t retired_slots()       const { return raw[4]; }
  uint32_t flush_slots()         const { return raw[5]; }
  uint32_t fe_bound_slots()      const { return raw[6]; }
  uint32_t be_bound_slots()      const { return raw[7]; }
  uint32_t local_flush_cyc()     const { return raw[8]; }
  uint32_t donor_flush_cyc()     const { return raw[9]; }
  uint32_t local_squashed_uops() const { return raw[10]; }
  uint32_t donor_squashed_uops() const { return raw[11]; }
  uint32_t fe_empty_cyc()        const { return raw[12]; }
  uint32_t fe_icache_miss_cyc()  const { return raw[13]; }
  uint32_t fe_bpu_bubble_cyc()   const { return raw[14]; }
  uint32_t rob_full_core_cyc()   const { return raw[15]; }
  uint32_t rob_full_mem_cyc()    const { return raw[16]; }
  uint32_t disp_q_full_cyc()     const { return raw[17]; }
  uint32_t local_iq_full_cyc()   const { return raw[18]; }
  uint32_t donor_iq_full_cyc()   const { return raw[19]; }
  uint32_t prf_or_dep_stall_cyc()const { return raw[20]; }
  uint32_t muldiv_fp_busy_cyc()  const { return raw[21]; }
  uint32_t xslice_wakeup_events()const { return raw[22]; }
  uint32_t lq_full_cyc()         const { return raw[23]; }
  uint32_t sq_full_cyc()         const { return raw[24]; }
  uint32_t l1d_miss_cnt()        const { return raw[25]; }
  uint32_t l1d_miss_busy_cyc()   const { return raw[26]; }
  uint32_t mshr_full_cyc()       const { return raw[27]; }

  bool ValidateConservation(std::string* err = nullptr) const {
    const uint64_t l1_sum = static_cast<uint64_t>(alloc_slots()) +
                            static_cast<uint64_t>(flush_slots()) +
                            static_cast<uint64_t>(fe_bound_slots()) +
                            static_cast<uint64_t>(be_bound_slots());
    if (l1_sum != static_cast<uint64_t>(total_slots())) {
      if (err) {
        std::ostringstream oss;
        oss << "TMA L1 slot conservation mismatch: alloc(" << alloc_slots()
            << ") + flush(" << flush_slots() << ") + fe(" << fe_bound_slots()
            << ") + be(" << be_bound_slots() << ") = " << l1_sum
            << " != total_slots(" << total_slots() << ")";
        *err = oss.str();
      }
      return false;
    }
    const uint64_t expected_slots =
        static_cast<uint64_t>(eff_width()) * static_cast<uint64_t>(active_cycles());
    if (eff_width() > 0 && expected_slots != static_cast<uint64_t>(total_slots())) {
      if (err) {
        std::ostringstream oss;
        oss << "TMA total_slots mismatch: eff_width(" << eff_width()
            << ") * active_cycles(" << active_cycles() << ") = " << expected_slots
            << " != total_slots(" << total_slots() << ")";
        *err = oss.str();
      }
      return false;
    }
    return true;
  }

  static constexpr const char* kNames[kTmaCoreCount] = {
      "active_cycles",       "eff_width",          "total_slots",
      "alloc_slots",         "retired_slots",      "flush_slots",
      "fe_bound_slots",      "be_bound_slots",     "local_flush_cyc",
      "donor_flush_cyc",     "local_squashed_uops","donor_squashed_uops",
      "fe_empty_cyc",        "fe_icache_miss_cyc", "fe_bpu_bubble_cyc",
      "rob_full_core_cyc",   "rob_full_mem_cyc",   "disp_q_full_cyc",
      "local_iq_full_cyc",   "donor_iq_full_cyc",  "prf_or_dep_stall_cyc",
      "muldiv_fp_busy_cyc",  "xslice_wakeup_events","lq_full_cyc",
      "sq_full_cyc",         "l1d_miss_cnt",       "l1d_miss_busy_cyc",
      "mshr_full_cyc",
  };
};

struct TmaDiagCounters {
  std::array<uint32_t, kTmaDiagCount> raw{};

  template <typename PortT>
  static TmaDiagCounters Capture(const PortT& flat_port) {
    TmaDiagCounters c;
    for (int i = 0; i < kTmaDiagCount; ++i) {
      c.raw[i] = ReadFlatWord32(flat_port, i);
    }
    return c;
  }

  static TmaDiagCounters Delta(const TmaDiagCounters& start,
                               const TmaDiagCounters& end) {
    TmaDiagCounters d;
    for (int i = 0; i < kTmaDiagCount; ++i) {
      d.raw[i] = static_cast<uint32_t>(end.raw[i] - start.raw[i]);
    }
    return d;
  }

  // Group A: Effective request blocked (0..5)
  uint32_t eff_blk_rob_cyc()         const { return raw[0]; }
  uint32_t eff_blk_sq_cyc()          const { return raw[1]; }
  uint32_t eff_blk_st_fifo_cyc()     const { return raw[2]; }
  uint32_t eff_blk_lq_cyc()          const { return raw[3]; }
  uint32_t eff_blk_mshr_cyc()        const { return raw[4]; }
  uint32_t eff_blk_dispq_cyc()       const { return raw[5]; }

  // Group B: Physical queue full (6..11)
  uint32_t phys_rob_full_cyc()       const { return raw[6]; }
  uint32_t phys_sq_full_cyc()        const { return raw[7]; }
  uint32_t phys_st_fifo_full_cyc()   const { return raw[8]; }
  uint32_t phys_lq_full_cyc()        const { return raw[9]; }
  uint32_t phys_mshr_bank_full_cyc() const { return raw[10]; }
  uint32_t phys_mshr_all_full_cyc()  const { return raw[11]; }

  // Group C: Commit / retire head blocked (12..14, strictly partitioned)
  uint32_t cmt_blk_store_drain_cyc() const { return raw[12]; }
  uint32_t cmt_blk_load_miss_cyc()   const { return raw[13]; }
  uint32_t cmt_blk_other_cyc()       const { return raw[14]; }

  // Group D: Branch-type redirects, BTB miss, RAS ovf, FTQ empty, guest feed (15..23)
  uint32_t redir_cond_br_cnt()       const { return raw[15]; }
  uint32_t redir_indir_jalr_cnt()    const { return raw[16]; }
  uint32_t redir_ret_ras_cnt()       const { return raw[17]; }
  uint32_t redir_jal_call_cnt()      const { return raw[18]; }
  uint32_t btb_miss_cnt()            const { return raw[19]; }
  uint32_t ras_overflow_cnt()        const { return raw[20]; }
  uint32_t ftq_empty_cyc()           const { return raw[21]; }
  uint32_t cvm_feed_starve_cyc()     const { return raw[22]; }
  uint32_t br_rec_fire_cnt()         const { return raw[23]; }

  bool ValidateOrthogonality(const TmaCoreCounters& core,
                             std::string* err = nullptr) const {
    auto fail = [&](const std::string& msg) {
      if (err) *err = msg;
      return false;
    };
    const uint32_t act = core.active_cycles();
    if (eff_blk_rob_cyc() > phys_rob_full_cyc())
      return fail("eff_blk_rob_cyc > phys_rob_full_cyc");
    if (eff_blk_sq_cyc() > phys_sq_full_cyc())
      return fail("eff_blk_sq_cyc > phys_sq_full_cyc");
    if (eff_blk_st_fifo_cyc() > phys_st_fifo_full_cyc())
      return fail("eff_blk_st_fifo_cyc > phys_st_fifo_full_cyc");
    if (eff_blk_lq_cyc() > phys_lq_full_cyc())
      return fail("eff_blk_lq_cyc > phys_lq_full_cyc");
    if (eff_blk_mshr_cyc() > phys_mshr_bank_full_cyc())
      return fail("eff_blk_mshr_cyc > phys_mshr_bank_full_cyc");
    if (phys_mshr_all_full_cyc() > phys_mshr_bank_full_cyc())
      return fail("phys_mshr_all_full_cyc > phys_mshr_bank_full_cyc");
    if (phys_rob_full_cyc() > act || phys_sq_full_cyc() > act ||
        phys_st_fifo_full_cyc() > act || phys_lq_full_cyc() > act ||
        phys_mshr_bank_full_cyc() > act)
      return fail("physical queue full cycle count exceeds active_cycles");
    if (phys_sq_full_cyc() > core.sq_full_cyc() ||
        phys_st_fifo_full_cyc() > core.sq_full_cyc())
      return fail("phys SQ/ST_FIFO full exceeds legacy union sq_full_cyc");
    if (phys_lq_full_cyc() > core.lq_full_cyc())
      return fail("phys_lq_full_cyc exceeds legacy union lq_full_cyc");
    const uint64_t cmt_sum = static_cast<uint64_t>(cmt_blk_store_drain_cyc()) +
                             static_cast<uint64_t>(cmt_blk_load_miss_cyc()) +
                             static_cast<uint64_t>(cmt_blk_other_cyc());
    if (cmt_sum > static_cast<uint64_t>(act))
      return fail("commit head blocked partition sum exceeds active_cycles");
    if (ftq_empty_cyc() > act)
      return fail("ftq_empty_cyc exceeds active_cycles");
    return true;
  }

  static constexpr const char* kNames[kTmaDiagCount] = {
      "eff_blk_rob_cyc",        "eff_blk_sq_cyc",          "eff_blk_st_fifo_cyc",
      "eff_blk_lq_cyc",         "eff_blk_mshr_cyc",        "eff_blk_dispq_cyc",
      "phys_rob_full_cyc",      "phys_sq_full_cyc",        "phys_st_fifo_full_cyc",
      "phys_lq_full_cyc",       "phys_mshr_bank_full_cyc", "phys_mshr_all_full_cyc",
      "cmt_blk_store_drain_cyc","cmt_blk_load_miss_cyc",   "cmt_blk_other_cyc",
      "redir_cond_br_cnt",      "redir_indir_jalr_cnt",    "redir_ret_ras_cnt",
      "redir_jal_call_cnt",     "btb_miss_cnt",            "ras_overflow_cnt",
      "ftq_empty_cyc",          "cvm_feed_starve_cyc",     "br_rec_fire_cnt",
  };
};

struct TmaPodCounters {
  std::array<uint32_t, kTmaPodCount> raw{};

  template <typename PortT>
  static TmaPodCounters Capture(const PortT& flat_port) {
    TmaPodCounters c;
    for (int i = 0; i < kTmaPodCount; ++i) {
      c.raw[i] = ReadFlatWord32(flat_port, i);
    }
    return c;
  }

  static TmaPodCounters Delta(const TmaPodCounters& start,
                              const TmaPodCounters& end) {
    TmaPodCounters d;
    for (int i = 0; i < 7; ++i) {
      d.raw[i] = static_cast<uint32_t>(end.raw[i] - start.raw[i]);
    }
    d.raw[7] = end.raw[7];
    return d;
  }

  static constexpr const char* kNames[kTmaPodCount] = {
      "l0a_rdq_full_cyc",       "tile_l0_hit_cnt",     "tile_l0_miss_cnt",
      "tile_l0_bubble_cyc",     "donor_credit_stall_cyc","cross_slice_wu_cyc",
      "donor_br_redir_cnt",     "l0a_max_inflight_beats",
  };
};

struct TimedWindowEdge {
  uint64_t        sim_cycle = 0;
  uint64_t        mcycle    = 0;
  TmaCoreCounters core;
  TmaDiagCounters diag;
  TmaPodCounters  pod;
};

struct TimedWindowResult {
  size_t          start_edge_idx = 0;
  size_t          end_edge_idx   = 0;
  size_t          total_edges    = 0;
  uint64_t        start_mcycle   = 0;
  uint64_t        end_mcycle     = 0;
  uint64_t        mcycle_delta   = 0;
  TmaCoreCounters core;
  TmaDiagCounters diag;
  TmaPodCounters  pod;
};

class TimedWindowProbe {
 public:
  void Reset() { edges_.clear(); }

  void RecordEdge(uint64_t sim_cycle,
                  uint64_t mcycle_val,
                  const TmaCoreCounters& core,
                  const TmaDiagCounters& diag,
                  const TmaPodCounters& pod = TmaPodCounters{}) {
    TimedWindowEdge e;
    e.sim_cycle = sim_cycle;
    e.mcycle    = mcycle_val;
    e.core      = core;
    e.diag      = diag;
    e.pod       = pod;
    edges_.push_back(e);
  }

  template <typename CorePortT, typename DiagPortT>
  void ObserveMcycleRead(bool is_mcycle_read,
                         uint64_t sim_cycle,
                         uint64_t mcycle_val,
                         const CorePortT& core_port,
                         const DiagPortT& diag_port) {
    if (!is_mcycle_read) return;
    RecordEdge(sim_cycle, mcycle_val,
               TmaCoreCounters::Capture(core_port),
               TmaDiagCounters::Capture(diag_port));
  }

  template <typename CorePortT, typename DiagPortT, typename PodPortT>
  void ObserveMcycleRead(bool is_mcycle_read,
                         uint64_t sim_cycle,
                         uint64_t mcycle_val,
                         const CorePortT& core_port,
                         const DiagPortT& diag_port,
                         const PodPortT& pod_port) {
    if (!is_mcycle_read) return;
    RecordEdge(sim_cycle, mcycle_val,
               TmaCoreCounters::Capture(core_port),
               TmaDiagCounters::Capture(diag_port),
               TmaPodCounters::Capture(pod_port));
  }

  const std::vector<TimedWindowEdge>& Edges() const { return edges_; }

  bool ExtractUniqueWindow(uint64_t expected_cycles,
                           TimedWindowResult* out,
                           std::string* err = nullptr,
                           bool require_active_exact = true) const {
    std::vector<std::pair<size_t, size_t>> matches;
    for (size_t i = 0; i < edges_.size(); ++i) {
      for (size_t j = i + 1; j < edges_.size(); ++j) {
        if (edges_[j].mcycle >= edges_[i].mcycle &&
            (edges_[j].mcycle - edges_[i].mcycle) == expected_cycles) {
          matches.emplace_back(i, j);
        }
      }
    }
    if (matches.size() != 1) {
      if (err) {
        std::ostringstream oss;
        oss << "Expected exactly 1 mcycle-edge pair matching delta=" << expected_cycles
            << ", found " << matches.size() << " across " << edges_.size() << " edges";
        *err = oss.str();
      }
      return false;
    }
    const size_t si = matches[0].first;
    const size_t ei = matches[0].second;
    TimedWindowResult r;
    r.start_edge_idx = si;
    r.end_edge_idx   = ei;
    r.total_edges    = edges_.size();
    r.start_mcycle   = edges_[si].mcycle;
    r.end_mcycle     = edges_[ei].mcycle;
    r.mcycle_delta   = expected_cycles;
    r.core           = TmaCoreCounters::Delta(edges_[si].core, edges_[ei].core);
    r.diag           = TmaDiagCounters::Delta(edges_[si].diag, edges_[ei].diag);
    r.pod            = TmaPodCounters::Delta(edges_[si].pod,  edges_[ei].pod);

    if (require_active_exact && r.core.active_cycles() != expected_cycles) {
      if (err) {
        std::ostringstream oss;
        oss << "Timed-window active_cycles (" << r.core.active_cycles()
            << ") != expected_cycles (" << expected_cycles << ")";
        *err = oss.str();
      }
      return false;
    }
    if (!r.core.ValidateConservation(err)) return false;
    if (!r.diag.ValidateOrthogonality(r.core, err)) return false;

    if (out) *out = r;
    return true;
  }

  static void WriteWindowJson(std::ostream& os,
                              const TimedWindowResult& r,
                              const std::string& indent = "      ",
                              bool include_pod = true) {
    os << indent << "\"start_mcycle\": " << r.start_mcycle << ",\n"
       << indent << "\"end_mcycle\": " << r.end_mcycle << ",\n"
       << indent << "\"mcycle_delta\": " << r.mcycle_delta << ",\n"
       << indent << "\"start_edge_idx\": " << r.start_edge_idx << ",\n"
       << indent << "\"end_edge_idx\": " << r.end_edge_idx << ",\n"
       << indent << "\"total_edges\": " << r.total_edges << ",\n"
       << indent << "\"legacy_tma\": {\n";
    for (int i = 0; i < kTmaCoreCount; ++i) {
      os << indent << "  \"" << TmaCoreCounters::kNames[i] << "\": " << r.core.raw[i]
         << (i + 1 < kTmaCoreCount ? "," : "") << "\n";
    }
    os << indent << "},\n"
       << indent << "\"diag_pmu\": {\n";
    for (int i = 0; i < kTmaDiagCount; ++i) {
      os << indent << "  \"" << TmaDiagCounters::kNames[i] << "\": " << r.diag.raw[i]
         << (i + 1 < kTmaDiagCount ? "," : "") << "\n";
    }
    os << indent << "}";
    if (include_pod) {
      os << ",\n" << indent << "\"pod_tma\": {\n";
      for (int i = 0; i < kTmaPodCount; ++i) {
        os << indent << "  \"" << TmaPodCounters::kNames[i] << "\": " << r.pod.raw[i]
           << (i + 1 < kTmaPodCount ? "," : "") << "\n";
      }
      os << indent << "}\n";
    } else {
      os << "\n";
    }
  }

 private:
  std::vector<TimedWindowEdge> edges_;
};

}  // namespace mosaic
