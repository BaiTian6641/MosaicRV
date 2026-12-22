// ============================================================================
// tb_dispatch.cpp -- CASE=dispatch.cluster_affinity.
//
// The standalone allocation-affinity fixture. The core-level fabric cases
// observe the affinity through grant evidence; this driver observes it where it
// is decided (mosaic_dispatch_tb: the per-lane pre-allocation cluster target,
// the home-bank hint derived from it, and the insert port each macro actually
// leaves through).
//
// The rule the fixture holds dispatch to (rtl/core/backend/mosaic_dispatch.sv, "The
// affinity walk"):
//
//   * a MUL/DIV or FP macro is pinned to cluster 0 (the shared-unit route) and
//     consumes no walk slot;
//   * a memory, system or vector macro leaves through its own port and
//     consumes no walk slot;
//   * every other accepted macro takes cluster (cursor + preceding walk slots
//     of its own bundle) % clusters, and the cursor advances once per accepted
//     walk-slot macro -- not once per accepted lane.
//
// The last line is the defect this fixture exists to keep closed: advancing by
// the raw bundle width let a shared macro consume a nominal cluster slot, so a
// repeated {MUL, ADD} bundle sent every ADD to only every second cluster and
// starved the rest (four clusters: ADDs reached 1 and 3 only; cluster 2 saw no
// work at all).
//
// The fixture never hardcodes a geometry: the cluster count, bank count and
// export widths come from the elaborated DUT, so the same driver checks the
// shipping build (2 clusters, 4 banks) and scratch builds with MOSAIC_CLUSTERS
// in 1..4 and MOSAIC_PRF_BANKS in 2..4 (tools/run_alloc_hint_controls.py builds
// those variants from rewritten scratch packages). The bank hint is checked as
// `target % banks` on every offered lane of every bundle -- under three
// clusters and two banks the two lanes of an {ADD, ADD} bundle at cursor 1 must
// hint banks 1 and 0, the exact case the single group-wide lane-0 hint
// mis-biased.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_dispatch_tb.h"
#include "sim_common.h"

namespace {

using mosaic::ClockDriver;
using mosaic::Options;
using mosaic::Reporter;

std::string Dec(uint64_t value) { return std::to_string(value); }

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

void Require(bool ok, const std::string& where, const std::string& detail) {
  if (!ok) Fail(where, detail);
}

// The macro kinds the fixture presents. The encodings are the real RV64IM
// ones; the decoder classifies them and dispatch routes on the classification,
// so the model's kind and the hardware's agree by construction.
enum class Kind { kAlu, kMul, kBranch, kStore, kLoad, kCsr };

uint32_t Encode(const Kind kind, const uint32_t rd) {
  switch (kind) {
    case Kind::kAlu: return 0x33u | (rd << 7);                  // add rd, x0, x0
    case Kind::kMul: return 0x33u | (rd << 7) | (0x01u << 25);  // mul rd, x0, x0
    case Kind::kBranch: return 0x63u;                           // beq x0, x0, 0
    case Kind::kStore: return 0x3023u;                          // sd x0, 0(x0)
    case Kind::kLoad: return 0x3003u | (rd << 7);               // ld rd, 0(x0)
    case Kind::kCsr: return 0x73u | (1u << 12) | (0x300u << 20);
    // csrrw x0, mstatus, x0
  }
  return 0;
}

struct Lane {
  Kind kind;
  uint32_t rd;
};

// A walk-slot macro leaves through a cluster insert port and advances the
// cursor; a shared macro is pinned to cluster 0 and advances nothing; an
// off-route macro leaves through the memory or system port and advances
// nothing.
bool IsShared(const Kind k) { return k == Kind::kMul; }
bool IsOffRoute(const Kind k) {
  return k == Kind::kStore || k == Kind::kLoad || k == Kind::kCsr;
}
// A prefix-terminal macro (branch, memory, system) closes the allocation
// prefix: no younger lane is offered in the same bundle.
bool IsPrefixTerminal(const Kind k) {
  return k == Kind::kBranch || IsOffRoute(k);
}

struct Route {
  bool to_cluster = false;
  uint32_t cluster = 0;
  bool to_mem = false;
  bool to_sys = false;
};

// The reference model of the walk. One instance per case run; the cursor lives
// here exactly as it lives in the RTL.
class AffinityModel {
 public:
  struct Pending {
    uint32_t lane;
    Kind kind;
    Route route;
  };

  AffinityModel(const uint32_t clusters, const uint32_t banks)
      : clusters_(clusters), banks_(banks) {}

  struct BundleExpectation {
    std::vector<uint32_t> target;
    std::vector<uint32_t> bank;
    uint32_t offered = 0;
  };

  // Offer one bundle: return the per-lane expected target cluster and bank
  // hint, and queue the expected insert routes in program order.
  BundleExpectation Offer(const std::vector<Lane>& lanes) {
    BundleExpectation e;
    const uint32_t width = static_cast<uint32_t>(lanes.size());
    // The eligible prefix: lane 0 always (this fixture never presents an
    // illegal head), a younger lane only when it is not prefix-terminal.
    e.offered = 0;
    for (uint32_t k = 0; k < width; k++) {
      if (k == 0 || !IsPrefixTerminal(lanes[k].kind)) {
        e.offered = k + 1;
      } else {
        break;
      }
    }
    e.target.assign(width, 0);
    e.bank.assign(width, 0);
    uint32_t rank = 0;
    for (uint32_t k = 0; k < e.offered; k++) {
      const Kind kind = lanes[k].kind;
      uint32_t tgt;
      if (IsShared(kind)) {
        tgt = 0;                       // the shared route, no walk slot
      } else if (IsOffRoute(kind)) {
        tgt = cursor_;                 // own port, no walk slot
      } else {
        tgt = (cursor_ + rank) % clusters_;
        rank++;
      }
      e.target[k] = tgt;
      e.bank[k] = tgt % banks_;
      Route r;
      if (IsShared(kind)) {
        r.to_cluster = true;
        r.cluster = 0;
      } else if (IsOffRoute(kind)) {
        r.to_mem = kind == Kind::kStore || kind == Kind::kLoad;
        r.to_sys = kind == Kind::kCsr;
      } else {
        r.to_cluster = true;
        r.cluster = tgt;
      }
      pending_.push_back(Pending{k, kind, r});
    }
    cursor_ = (cursor_ + rank) % clusters_;
    return e;
  }

  // Consume the oldest pending macro the cycle can serve: `served` must say
  // whether this pending entry's route fired this cycle. Returns false (and
  // leaves the queue alone) when the oldest entry cannot be served, which is
  // exactly the insert order the dispatch queue pops in.
  template <typename Served>
  bool ConsumeOldest(const Served& served, Pending* out) {
    if (pending_.empty() || !served(pending_.front())) return false;
    *out = pending_.front();
    pending_.pop_front();
    return true;
  }
  bool empty() const { return pending_.empty(); }
  size_t pending_count() const { return pending_.size(); }

 private:
  uint32_t clusters_;
  uint32_t banks_;
  uint32_t cursor_ = 0;
  std::deque<Pending> pending_;
};

// ---------------------------------------------------------------- the driver
class Driver {
 public:
  Driver(Vmosaic_dispatch_tb* dut, ClockDriver* clk)
      : dut_(dut), clk_(clk) {}

  void Reset(const int cycles) {
    for (int i = 0; i < cycles; i++) {
      DriveInputs({});
      dut_->rst = 1;
      dut_->eval();
      dut_->clk = 1;
      dut_->eval();
      clk_->Tick();
      dut_->clk = 0;
      dut_->eval();
    }
    dut_->rst = 0;
    dut_->eval();
  }

  // Present one bundle: check the offered prefix and the allocation-time
  // per-lane exports against the model, take the allocation edge, then drain
  // the queue and check every insert route.
  void Present(AffinityModel* model, const std::vector<Lane>& lanes,
               const std::string& where) {
    const uint32_t width = static_cast<uint32_t>(lanes.size());
    Require(width >= 1, where, "a bundle presents at least lane 0");
    Require(width <= static_cast<uint32_t>(lane_count_), where,
            "the bundle is wider than the DUT's allocation width");
    DriveInputs(lanes);
    dut_->eval();

    const AffinityModel::BundleExpectation e = model->Offer(lanes);

    uint32_t seen = 0;
    for (uint32_t k = 0; k < lane_count_; k++) {
      if (dut_->alloc_seen[k]) seen = k + 1;
    }
    Require(seen == e.offered, where,
            "dispatch offered " + Dec(seen) + " lanes but the model offers " +
                Dec(e.offered));

    // The per-lane pre-allocation affinity and its home-bank hint. Both
    // exports are packed one field per lane at the export width the geometry
    // reported; the driver reads them lane-wise with that stride.
    for (uint32_t k = 0; k < e.offered; k++) {
      const uint32_t tgt =
          (dut_->tgt_hint >> (k * tgt_w_)) & tgt_mask_;
      const uint32_t bank =
          (dut_->bank_hint >> (k * bank_w_)) & bank_mask_;
      Require(tgt == e.target[k], where,
              "lane " + Dec(k) + " target export is " + Dec(tgt) +
                  " but the model says " + Dec(e.target[k]));
      Require(bank == e.bank[k], where,
              "lane " + Dec(k) + " bank hint is " + Dec(bank) +
                  " but the model says " + Dec(e.bank[k]) + " (target " +
                  Dec(e.target[k]) + " % " + Dec(banks_) + ")");
      hint_checks_++;
    }
    hint_bundles_++;

    dut_->clk = 1;
    dut_->eval();
    clk_->Tick();
    dut_->clk = 0;
    dut_->eval();

    DriveInputs({});
    Drain(model, where);
  }

  // Drain every queued macro, checking each insert against the model's FIFO.
  // The queue pops in program order, so the fires of one cycle are consumed
  // oldest-first: a fire on a lower cluster number may belong to a younger
  // pending macro only after every older pending macro has been consumed.
  void Drain(AffinityModel* model, const std::string& where) {
    uint32_t idle = 0;
    while (!model->empty() && idle < 64) {
      bool progress = false;
      dut_->eval();

      const uint32_t cls_fire = dut_->o_cls_fire;
      const bool mem_fire = dut_->o_mem_fire != 0;
      const bool sys_fire = dut_->o_sys_fire != 0;
      bool cls_used[5] = {false, false, false, false, false};
      bool mem_used = false;
      bool sys_used = false;

      while (model->ConsumeOldest(
          [&](const AffinityModel::Pending& p) {
            if (p.route.to_cluster) {
              if (p.route.cluster < 5 && ((cls_fire >> p.route.cluster) & 1u) &&
                  !cls_used[p.route.cluster]) {
                cls_used[p.route.cluster] = true;
                lane_of_fire_ = (dut_->o_cls_lane >> (2 * p.route.cluster)) & 3u;
                fired_cluster_ = p.route.cluster;
                return true;
              }
              return false;
            }
            if (p.route.to_mem) {
              if (mem_fire && !mem_used) {
                mem_used = true;
                return true;
              }
              return false;
            }
            if (p.route.to_sys) {
              if (sys_fire && !sys_used) {
                sys_used = true;
                return true;
              }
              return false;
            }
            return false;
          },
          &consumed_)) {
        const AffinityModel::Pending& p = consumed_;
        if (p.route.to_cluster) {
          Require(p.lane == lane_of_fire_, where,
                  "cluster " + Dec(fired_cluster_) + " took the macro of lane " +
                      Dec(lane_of_fire_) + " but the model says lane " +
                      Dec(p.lane));
          if (IsShared(p.kind)) {
            Require(fired_cluster_ == 0, where,
                    "a shared-class macro left through cluster " +
                        Dec(fired_cluster_) +
                        ", but the shared route is cluster 0");
            shared_inserts_[fired_cluster_]++;
          } else {
            alu_inserts_[fired_cluster_]++;
          }
          walk_inserts_++;
        }
        progress = true;
      }

      // Every fire must have been consumed by a pending macro; a fire the
      // model cannot name means the DUT inserted something unexpected.
      for (uint32_t c = 0; c < clusters_; c++) {
        if (((cls_fire >> c) & 1u) && !cls_used[c]) {
          Fail(where, "cluster " + Dec(c) +
                          " fired with no pending cluster macro for it");
        }
      }
      if (mem_fire && !mem_used) {
        Fail(where, "the memory port fired with no pending memory macro");
      }
      if (sys_fire && !sys_used) {
        Fail(where, "the system port fired with no pending system macro");
      }
      if (cls_fire != 0 || mem_fire || sys_fire) progress = true;

      dut_->clk = 1;
      dut_->eval();
      clk_->Tick();
      dut_->clk = 0;
      dut_->eval();
      idle = progress ? 0 : idle + 1;
    }
    Require(model->empty(), where,
            "the dispatch queue did not drain: " +
                Dec(static_cast<uint32_t>(model->pending_count())) +
                " macros were still queued after 64 idle cycles");
  }

  // Coverage counters, read by the phases.
  const std::vector<uint32_t>& alu_inserts() const { return alu_inserts_; }
  const std::vector<uint32_t>& shared_inserts() const { return shared_inserts_; }
  uint64_t walk_inserts() const { return walk_inserts_; }
  uint64_t hint_checks() const { return hint_checks_; }
  uint64_t hint_bundles() const { return hint_bundles_; }

  // One-time geometry capture from the elaborated DUT.
  void CaptureGeometry() {
    clusters_ = dut_->o_clusters;
    banks_ = dut_->o_banks;
    lane_count_ = static_cast<uint32_t>(dut_->o_lanes);
    Require(clusters_ >= 1 && clusters_ <= 4, "geometry",
            "the DUT reports " + Dec(clusters_) + " clusters");
    Require(banks_ >= 1, "geometry",
            "the DUT reports " + Dec(banks_) + " PRF banks");
    Require(lane_count_ >= 1 && lane_count_ <= 4, "geometry",
            "the DUT reports " + Dec(lane_count_) + " allocation lanes");
    // The export fields sit one per lane slot, so the readable width is the
    // export width and the lane stride is 1 bit.
    Require(dut_->o_tgt_w == 1 || dut_->o_tgt_w == 2, "geometry",
            "unexpected target export width " + Dec(dut_->o_tgt_w));
    Require(dut_->o_bank_w >= 1 && dut_->o_bank_w <= 2, "geometry",
            "unexpected bank export width " + Dec(dut_->o_bank_w));
    tgt_w_ = dut_->o_tgt_w;
    bank_w_ = dut_->o_bank_w;
    tgt_mask_ = (1u << dut_->o_tgt_w) - 1u;
    bank_mask_ = (1u << dut_->o_bank_w) - 1u;
    alu_inserts_.assign(clusters_, 0);
    shared_inserts_.assign(clusters_, 0);
  }

 private:
  void DriveInputs(const std::vector<Lane>& lanes) {
    for (uint32_t k = 0; k < lane_count_; k++) {
      const bool v = k < lanes.size();
      dut_->in_valid[k] = v ? 1 : 0;
      dut_->in_insn[k] = v ? Encode(lanes[k].kind, lanes[k].rd) : 0;
      dut_->in_pc[k] = v ? (0x80000000ull + 4ull * k) : 0;
    }
  }

  Vmosaic_dispatch_tb* dut_;
  ClockDriver* clk_;
  uint32_t clusters_ = 1;
  uint32_t banks_ = 1;
  uint32_t lane_count_ = 2;
  uint32_t tgt_mask_ = 1;
  uint32_t bank_mask_ = 1;
  uint32_t tgt_w_ = 1;
  uint32_t bank_w_ = 1;
  // Fire bookkeeping for the drain loop's lambda.
  uint32_t lane_of_fire_ = 0;
  uint32_t fired_cluster_ = 0;
  AffinityModel::Pending consumed_{};
  std::vector<uint32_t> alu_inserts_;
  std::vector<uint32_t> shared_inserts_;
  uint64_t walk_inserts_ = 0;
  uint64_t hint_checks_ = 0;
  uint64_t hint_bundles_ = 0;
};

// ------------------------------------------------------------------ phases

// The C4/W2 starvation case: a repeated {shared, ALU} bundle. The shared macro
// consumes no walk slot, so the ALU lane must visit every cluster in turn --
// under the advance-by-bundle-width defect it only ever reached every second
// cluster (four clusters: 1 and 3 only; cluster 2 never received work).
void PhaseMixedSharedAlu(Driver* d, AffinityModel* m) {
  const std::string where = "mixed-shared-alu";
  const uint32_t clusters = static_cast<uint32_t>(d->alu_inserts().size());
  for (uint32_t i = 0; i < 3 * clusters + 3; i++) {
    d->Present(m, {Lane{Kind::kMul, 5}, Lane{Kind::kAlu, 6}}, where);
  }
  // The mirrored bundle, so the starvation of the *first* lane is covered too.
  for (uint32_t i = 0; i < clusters + 1; i++) {
    d->Present(m, {Lane{Kind::kAlu, 7}, Lane{Kind::kMul, 8}}, where);
  }
  // Two shared macros: both pinned to cluster 0, no walk advance at all.
  for (uint32_t i = 0; i < 3; i++) {
    d->Present(m, {Lane{Kind::kMul, 9}, Lane{Kind::kMul, 10}}, where);
  }
}

// The plain walk: an all-ALU stream advances the cursor once per lane, so the
// bundles sweep the whole queue set in allocation order.
void PhaseWalkParity(Driver* d, AffinityModel* m) {
  const std::string where = "walk-parity";
  const uint32_t clusters = static_cast<uint32_t>(d->alu_inserts().size());
  for (uint32_t i = 0; i < 3 * clusters + 3; i++) {
    d->Present(m, {Lane{Kind::kAlu, 11}, Lane{Kind::kAlu, 12}}, where);
  }
}

// The off-route macros are allocated and queued but take no walk slot: a
// system, store or load bundle must leave the cursor exactly where it was, and
// the branch (a prefix-terminal walk macro) must advance it by exactly one.
void PhaseOffRouteNoSlot(Driver* d, AffinityModel* m) {
  const std::string where = "off-route-no-slot";
  d->Present(m, {Lane{Kind::kAlu, 13}, Lane{Kind::kAlu, 14}}, where);
  d->Present(m, {Lane{Kind::kCsr, 0}}, where);
  d->Present(m, {Lane{Kind::kAlu, 15}, Lane{Kind::kAlu, 16}}, where);
  d->Present(m, {Lane{Kind::kStore, 0}}, where);
  d->Present(m, {Lane{Kind::kLoad, 17}}, where);
  d->Present(m, {Lane{Kind::kAlu, 18}, Lane{Kind::kAlu, 19}}, where);
  d->Present(m, {Lane{Kind::kBranch, 0}}, where);
  d->Present(m, {Lane{Kind::kAlu, 20}, Lane{Kind::kAlu, 21}}, where);
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_dispatch_tb dut;

  if (options.case_id != "dispatch.cluster_affinity") {
    Fail("case", "unknown case id '" + options.case_id +
                     "': expected dispatch.cluster_affinity");
  }

  bool passed = true;
  std::string detail;
  try {
    Driver driver(&dut, &clk);
    driver.Reset(4);
    driver.CaptureGeometry();
    Require(dut.o_lanes >= 2, "geometry",
            "this case presents two-lane bundles, but the DUT has " +
                Dec(static_cast<uint32_t>(dut.o_lanes)) + " allocation lanes");

    const uint32_t clusters = static_cast<uint32_t>(dut.o_clusters);
    const uint32_t banks = dut.o_banks;
    AffinityModel model(clusters, banks);

    // Phase order is deliberate: the starvation subject first (a defect there
    // is the case's name), then the plain walk, then the off-route cursor
    // discipline. Each phase resets nothing -- the cursor continuity across
    // phases is itself part of the check, and the model carries it.
    PhaseMixedSharedAlu(&driver, &model);
    PhaseWalkParity(&driver, &model);
    PhaseOffRouteNoSlot(&driver, &model);

    // Coverage: every built cluster received walk-class work (the shipped
    // control the SINGLE_CLUSTER mutant must break), and every shared macro
    // went through cluster 0's queue.
    std::string gaps;
    bool covered = true;
    for (uint32_t c = 0; c < clusters; c++) {
      if (driver.alu_inserts()[c] == 0) {
        covered = false;
        gaps += " c" + Dec(c);
      }
      if (c > 0 && driver.shared_inserts()[c] != 0) {
        covered = false;
        gaps += " shared@c" + Dec(c);
      }
    }
    Require(covered, "coverage", "cluster coverage failed:" + gaps);
    Require(clusters == 0 || driver.shared_inserts()[0] > 0, "coverage",
            "no shared-class macro was ever inserted, so the shared route was "
            "not exercised");
    // Anti-vacuity: the checks ran, and the queue actually drained macros.
    Require(driver.hint_checks() > 0, "coverage",
            "no allocation-time hint was ever checked");
    Require(driver.hint_bundles() > 0, "coverage",
            "no bundle was ever offered");
    Require(driver.walk_inserts() > 0, "coverage",
            "no walk-class macro was ever inserted");

    detail = Dec(driver.hint_bundles()) + " bundles, " +
             Dec(driver.hint_checks()) + " per-lane hint checks, " +
             Dec(driver.walk_inserts()) +
             " walk inserts over " + Dec(clusters) + " clusters and " +
             Dec(banks) + " banks, ALU per cluster " +
             Dec(driver.alu_inserts()[0]) + ".." +
             Dec(driver.alu_inserts()[clusters - 1]);
    reporter.Check(true, "dispatch.cluster_affinity: " + detail);
  } catch (const std::runtime_error& f) {
    reporter.Mismatch(f.what(), "the affinity walk follows the model",
                      "the DUT disagreed");
    passed = false;
  }

  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
