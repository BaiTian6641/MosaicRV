// CASE=idec_queue.depth_and_push.
//
// Drives the three `mosaic_idec_queue` instances in
// sim/tb/mosaic_idec_queue_tb.sv -- (DEPTH, PUSH_W) = (8,1), (8,2), (32,2) --
// through interleaved group push, pop, full, empty, purge, hold and reset
// stimulus, and checks every one of them, every cycle, against an *independent*
// shadow model.
//
// Independence of the shadow model is the point of this file. The DUT is a
// shift register over positions plus an occupancy counter with a clamped pop and
// a "whole group fits after the pop" ready; the shadow model below is a
// `std::deque` of payload values with its own occupancy arithmetic. Nothing here
// calls or reuses the DUT's expression, so a bug in the clamp, the ready compare
// or the shift cannot cancel out against the same bug in the checker.
//
// Checks run every cycle on every instance:
//   * `push_ready`  equals (a whole group fits after *this cycle's* pop), from
//                   the model's own occupancy arithmetic
//   * `count`       equals the model's occupancy; `full` equals count == DEPTH
//   * `out0_*`      is the model's oldest entry; `out1_*` its second-oldest,
//                   with payload equality on pc/len/bits and the control word
//   * a whole group is taken or refused whole: a refused group is held on the
//     wire and, when the ready finally rises, must be taken with exactly the
//     same lanes in the same order -- nothing lost, nothing split
//   * `purge` drops everything and beats a simultaneous push
//   * `hold` freezes occupancy and both presented entries
//   * conservation: accepted lanes == emitted lanes + occupancy + purged lanes
//
// Coverage is counted and asserted at the end, so a stimulus change that stops
// reaching full / empty / purge / hold / a two-lane group / a refused group that
// is later accepted whole / out1_valid fails the case instead of quietly passing
// over a shorter path.

#include "sim_common.h"
#include "verilated.h"
#include "Vmosaic_idec_queue_tb.h"

#include <cstdint>
#include <cstdio>
#include <deque>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

namespace {

// Reset length. Fixed and documented here, per the sim/common convention.
constexpr int kResetCycles = 4;

// Directed phase lengths. Sized so the whole case stays far below the
// registry's 20000-cycle budget.
constexpr int kFillCap = 600;      // cycles allowed to reach full
constexpr int kDrainCap = 800;     // cycles allowed to reach empty
constexpr int kPurgeFill = 3;      // group pushes before a directed purge
constexpr int kHoldCycles = 8;     // cycles held with both sides offering
constexpr int kRandomCycles = 2600;
constexpr int kResetBurst = 2;
constexpr int kResetPeriod = 350;  // randomised phase reset cadence

constexpr unsigned kMaxReports = 12;

// The flattened control word the wrapper exposes for `mosaic_pkg::decode_ctl_t`.
// Its exact type comes from the generated header, so the driver never hard-codes
// the struct's layout; `Words` is checked so a changed struct breaks the build
// rather than silently comparing the wrong number of words.
using Ctl =
    std::remove_reference_t<decltype(Vmosaic_idec_queue_tb::d8w1_push_lane_ctl0)>;
static_assert(Ctl::Words == 10,
              "mosaic_pkg::decode_ctl_t width changed; update the top-word "
              "mask in RandomCtl()");

// decode_ctl_t is 309 bits (verified from the generated header); bits 309..319
// of the top 32-bit word do not exist, so they are kept zero on both the driven
// and the read-back value.
constexpr uint32_t kCtlTopMask = 0x1FFFFFu;

Ctl RandomCtl(mosaic::Rng& rng) {
  Ctl v;
  for (size_t i = 0; i < Ctl::Words; ++i) {
    v[i] = static_cast<EData>(rng.Next());
  }
  v[Ctl::Words - 1] &= kCtlTopMask;
  return v;
}

// One decoded-instruction payload: exactly the fields the queue carries
// (the queue preserves an instruction's own length and bits alongside its pc).
struct Lane {
  uint64_t pc = 0;
  uint32_t bits = 0;
  uint8_t len = 0;
  Ctl ctl{};
};

// Verilator exposes every top-level port as a member; the driver reaches them
// through pointers so all three instances share one code path.
struct Pins {
  uint8_t* push_valid = nullptr;
  uint8_t* push_count = nullptr;
  uint64_t* pc[2] = {nullptr, nullptr};
  Ctl* ctl[2] = {nullptr, nullptr};
  uint8_t* len[2] = {nullptr, nullptr};
  uint32_t* bits[2] = {nullptr, nullptr};
  uint8_t* push_ready = nullptr;
  uint8_t* pop_count = nullptr;

  uint8_t* out0_valid = nullptr;
  uint64_t* out0_pc = nullptr;
  Ctl* out0_ctl = nullptr;
  uint8_t* out0_len = nullptr;
  uint32_t* out0_bits = nullptr;

  uint8_t* out1_valid = nullptr;
  uint64_t* out1_pc = nullptr;
  Ctl* out1_ctl = nullptr;
  uint8_t* out1_len = nullptr;
  uint32_t* out1_bits = nullptr;

  uint8_t* purge = nullptr;
  uint8_t* hold = nullptr;
  uint8_t* count = nullptr;
  uint8_t* full = nullptr;
};

struct Ctrl {
  bool push_valid = false;
  uint8_t pop_count = 0;
  bool purge = false;
  bool hold = false;
  bool prefer_pair = false;
};

struct Instance {
  const char* name = "";
  unsigned depth = 1;
  unsigned push_w = 1;

  std::deque<Lane> items;
  std::vector<Lane> offer;  // the group currently on the push wires
  uint64_t next_pc = 1;
  bool want_pair = false;

  uint64_t accepted = 0;
  uint64_t emitted = 0;
  uint64_t purged = 0;

  // A refused group is held on the wire; remember it so the eventual acceptance
  // can be proved to carry exactly the same lanes in the same order.
  bool refused_pending = false;
  std::vector<Lane> refused_offer;

  // Per-instance coverage.
  bool saw_full = false;
  bool saw_empty = false;
  bool saw_purge = false;
  bool saw_hold = false;
  bool saw_group1 = false;
  bool saw_group2 = false;
  bool saw_refuse_then_accept = false;
  bool saw_out1 = false;

  uint64_t full_cycles = 0;
  uint64_t empty_cycles = 0;
  uint64_t hold_cycles = 0;
  uint64_t out1_cycles = 0;

  Pins pins;
  mosaic::Rng rng{1};
};

class Bench {
 public:
  Bench(const mosaic::Options& options, mosaic::Reporter& reporter,
        Vmosaic_idec_queue_tb* top)
      : rep_(reporter), top_(top), max_cycles_(options.max_cycles) {
    Add("u_d8w1", 8, 1, Options0(top), options.seed + 0x1001u);
    Add("u_d8w2", 8, 2, Options1(top), options.seed + 0x2002u);
    Add("u_d32w2", 32, 2, Options2(top), options.seed + 0x3003u);
    ctl_rng_ = mosaic::Rng(options.seed + 0xc0ffeeu);
  }

  uint64_t cycles() const { return cycles_; }
  uint64_t failures() const { return failures_; }
  int checks() const { return checks_; }
  uint64_t reset_cycles() const { return reset_cycles_; }
  bool Resetting() const { return reset_remaining_ > 0; }
  bool Exceeded() const { return cycles_ >= max_cycles_; }
  void PulseReset(int cycles) { reset_remaining_ = cycles; }

  static Ctrl Idle() { return Ctrl{}; }

  void Step(const Ctrl& c) {
    const bool rst = Resetting();
    top_->rst = rst ? 1 : 0;
    for (Instance& inst : inst_) SetInputs(inst, c, rst);

    // Low phase: settle this cycle's combinational outputs against this
    // cycle's inputs.
    top_->clk = 0;
    top_->eval();
    for (Instance& inst : inst_) Observe(inst, rst);

    // Rising edge, then back to the low phase.
    top_->clk = 1;
    top_->eval();
    top_->clk = 0;
    top_->eval();

    clock_.RisingEdge();
    ++cycles_;
    if (rst) {
      ++reset_cycles_;
      if (reset_remaining_ > 0) --reset_remaining_;
    }
  }

  // ---- directed helpers --------------------------------------------------

  bool AllFull() const {
    for (const Instance& inst : inst_) {
      if (inst.items.size() != inst.depth) return false;
    }
    return true;
  }

  bool AllEmpty() const {
    for (const Instance& inst : inst_) {
      if (!inst.items.empty()) return false;
    }
    return true;
  }

  void FillUntilFull() {
    Ctrl c;
    c.push_valid = true;
    c.prefer_pair = true;
    for (int i = 0; i < kFillCap && !AllFull() && !Exceeded(); ++i) Step(c);
  }

  void DrainAll() {
    Ctrl c;
    c.push_valid = false;
    c.pop_count = 2;
    for (int i = 0; i < kDrainCap && !AllEmpty() && !Exceeded(); ++i) Step(c);
  }

  void CheckClean(const char* what) {
    for (Instance& inst : inst_) {
      Expect(inst.name, what, 0, *inst.pins.count);
      Expect(inst.name, what, 0, *inst.pins.out0_valid);
      Expect(inst.name, what, 0, *inst.pins.out1_valid);
      Expect(inst.name, what, 0, *inst.pins.full);
    }
  }

  void CheckFull(const char* what) {
    for (Instance& inst : inst_) {
      Expect(inst.name, what, inst.depth, *inst.pins.count);
      Expect(inst.name, what, 1, *inst.pins.full);
    }
  }

  void CheckEmpty(const char* what) {
    for (Instance& inst : inst_) {
      Expect(inst.name, what, 0, *inst.pins.count);
      Expect(inst.name, what, 0, *inst.pins.out0_valid);
      Expect(inst.name, what, 0, *inst.pins.out1_valid);
    }
  }

  // At full with no pop, a whole group must be refused; once a pop makes room
  // for all of it, the same held group must be taken whole.
  void RefuseThenAccept() {
    Ctrl refused;
    refused.push_valid = true;
    refused.pop_count = 0;
    refused.prefer_pair = true;
    Step(refused);  // push_ready low at full -> refusal, group held

    Ctrl accept;
    accept.push_valid = true;
    accept.pop_count = 2;  // makes room for the whole held group
    accept.prefer_pair = true;
    Step(accept);
  }

  void PurgeDirected() {
    Ctrl fill;
    fill.push_valid = true;
    fill.prefer_pair = true;
    for (int i = 0; i < kPurgeFill && !Exceeded(); ++i) Step(fill);

    // Purge with a push simultaneously offered: the purge must win and the
    // group must not land.
    Ctrl purge;
    purge.push_valid = true;
    purge.purge = true;
    purge.pop_count = 0;
    Step(purge);
    Step(Idle());
    CheckEmpty("purge empties the queue and beats the simultaneous push");
  }

  void HoldDirected() {
    Ctrl fill;
    fill.push_valid = true;
    fill.prefer_pair = true;
    for (int i = 0; i < kPurgeFill && !Exceeded(); ++i) Step(fill);

    // Hold with both a push and a two-entry pop offered: occupancy and both
    // presented entries must not move.
    const size_t before[kInstanceCount] = {inst_[0].items.size(),
                                           inst_[1].items.size(),
                                           inst_[2].items.size()};
    Ctrl hold;
    hold.push_valid = true;
    hold.pop_count = 2;
    hold.hold = true;
    for (int i = 0; i < kHoldCycles && !Exceeded(); ++i) Step(hold);
    for (uint32_t i = 0; i < kInstanceCount; ++i) {
      Expect(inst_[i].name, "hold freezes occupancy", before[i],
             inst_[i].items.size());
    }
  }

  void RandomPhase() {
    int since_reset = kResetPeriod - 120;  // exercise a reset burst early
    for (int i = 0; i < kRandomCycles && !Exceeded(); ++i) {
      if (Resetting()) {
        Step(Idle());
        continue;
      }
      if (++since_reset >= kResetPeriod) {
        since_reset = 0;
        PulseReset(kResetBurst);
        Step(Idle());
        continue;
      }
      Ctrl c;
      c.push_valid = ctl_rng_.Chance(60);
      c.pop_count = static_cast<uint8_t>(ctl_rng_.Below(3));
      c.purge = ctl_rng_.Chance(3);
      c.hold = ctl_rng_.Chance(6);
      c.prefer_pair = ctl_rng_.Chance(50);
      Step(c);
    }
  }

  void ReportCoverage() {
    for (Instance& inst : inst_) {
      const char* n = inst.name;
      Require(inst.saw_full, n, "coverage: never reached full");
      Require(inst.saw_empty, n, "coverage: never reached empty");
      Require(inst.saw_purge, n, "coverage: never purged");
      Require(inst.saw_hold, n, "coverage: never held");
      Require(inst.saw_out1, n, "coverage: out1_valid never high");
      Require(inst.saw_refuse_then_accept, n,
              "coverage: refused group never accepted whole");
      if (inst.push_w == 1) {
        Require(inst.saw_group1, n, "coverage: no one-lane group accepted");
      } else {
        Require(inst.saw_group2, n, "coverage: no two-lane group accepted");
      }
      CheckConservation(inst);
      std::fprintf(stderr,
                   "  %-8s depth=%u push_w=%u accepted=%llu emitted=%llu "
                   "purged=%llu occupancy=%zu full=%llu empty=%llu hold=%llu "
                   "out1=%llu\n",
                   inst.name, inst.depth, inst.push_w,
                   (unsigned long long)inst.accepted,
                   (unsigned long long)inst.emitted,
                   (unsigned long long)inst.purged, inst.items.size(),
                   (unsigned long long)inst.full_cycles,
                   (unsigned long long)inst.empty_cycles,
                   (unsigned long long)inst.hold_cycles,
                   (unsigned long long)inst.out1_cycles);
    }
  }

 private:
  static constexpr uint32_t kInstanceCount = 3;

  // Pins builders, one per instance so the pointer wiring is written once.
  static Pins Options0(Vmosaic_idec_queue_tb* t) {
    Pins p;
    p.push_valid = &t->d8w1_push_valid;
    p.push_count = &t->d8w1_push_count;
    p.pc[0] = &t->d8w1_push_lane_pc0;
    p.ctl[0] = &t->d8w1_push_lane_ctl0;
    p.len[0] = &t->d8w1_push_lane_len0;
    p.bits[0] = &t->d8w1_push_lane_bits0;
    p.push_ready = &t->d8w1_push_ready;
    p.pop_count = &t->d8w1_pop_count;
    p.out0_valid = &t->d8w1_out0_valid;
    p.out0_pc = &t->d8w1_out0_pc;
    p.out0_ctl = &t->d8w1_out0_ctl;
    p.out0_len = &t->d8w1_out0_len;
    p.out0_bits = &t->d8w1_out0_bits;
    p.out1_valid = &t->d8w1_out1_valid;
    p.out1_pc = &t->d8w1_out1_pc;
    p.out1_ctl = &t->d8w1_out1_ctl;
    p.out1_len = &t->d8w1_out1_len;
    p.out1_bits = &t->d8w1_out1_bits;
    p.purge = &t->d8w1_purge;
    p.hold = &t->d8w1_hold;
    p.count = &t->d8w1_count;
    p.full = &t->d8w1_full;
    return p;
  }

  static Pins Options1(Vmosaic_idec_queue_tb* t) {
    Pins p;
    p.push_valid = &t->d8w2_push_valid;
    p.push_count = &t->d8w2_push_count;
    p.pc[0] = &t->d8w2_push_lane_pc0;
    p.pc[1] = &t->d8w2_push_lane_pc1;
    p.ctl[0] = &t->d8w2_push_lane_ctl0;
    p.ctl[1] = &t->d8w2_push_lane_ctl1;
    p.len[0] = &t->d8w2_push_lane_len0;
    p.len[1] = &t->d8w2_push_lane_len1;
    p.bits[0] = &t->d8w2_push_lane_bits0;
    p.bits[1] = &t->d8w2_push_lane_bits1;
    p.push_ready = &t->d8w2_push_ready;
    p.pop_count = &t->d8w2_pop_count;
    p.out0_valid = &t->d8w2_out0_valid;
    p.out0_pc = &t->d8w2_out0_pc;
    p.out0_ctl = &t->d8w2_out0_ctl;
    p.out0_len = &t->d8w2_out0_len;
    p.out0_bits = &t->d8w2_out0_bits;
    p.out1_valid = &t->d8w2_out1_valid;
    p.out1_pc = &t->d8w2_out1_pc;
    p.out1_ctl = &t->d8w2_out1_ctl;
    p.out1_len = &t->d8w2_out1_len;
    p.out1_bits = &t->d8w2_out1_bits;
    p.purge = &t->d8w2_purge;
    p.hold = &t->d8w2_hold;
    p.count = &t->d8w2_count;
    p.full = &t->d8w2_full;
    return p;
  }

  static Pins Options2(Vmosaic_idec_queue_tb* t) {
    Pins p;
    p.push_valid = &t->d32w2_push_valid;
    p.push_count = &t->d32w2_push_count;
    p.pc[0] = &t->d32w2_push_lane_pc0;
    p.pc[1] = &t->d32w2_push_lane_pc1;
    p.ctl[0] = &t->d32w2_push_lane_ctl0;
    p.ctl[1] = &t->d32w2_push_lane_ctl1;
    p.len[0] = &t->d32w2_push_lane_len0;
    p.len[1] = &t->d32w2_push_lane_len1;
    p.bits[0] = &t->d32w2_push_lane_bits0;
    p.bits[1] = &t->d32w2_push_lane_bits1;
    p.push_ready = &t->d32w2_push_ready;
    p.pop_count = &t->d32w2_pop_count;
    p.out0_valid = &t->d32w2_out0_valid;
    p.out0_pc = &t->d32w2_out0_pc;
    p.out0_ctl = &t->d32w2_out0_ctl;
    p.out0_len = &t->d32w2_out0_len;
    p.out0_bits = &t->d32w2_out0_bits;
    p.out1_valid = &t->d32w2_out1_valid;
    p.out1_pc = &t->d32w2_out1_pc;
    p.out1_ctl = &t->d32w2_out1_ctl;
    p.out1_len = &t->d32w2_out1_len;
    p.out1_bits = &t->d32w2_out1_bits;
    p.purge = &t->d32w2_purge;
    p.hold = &t->d32w2_hold;
    p.count = &t->d32w2_count;
    p.full = &t->d32w2_full;
    return p;
  }

  void Add(const char* name, unsigned depth, unsigned push_w, Pins pins,
           uint64_t seed) {
    Instance inst;
    inst.name = name;
    inst.depth = depth;
    inst.push_w = push_w;
    inst.pins = pins;
    inst.rng = mosaic::Rng(seed);
    inst.offer.clear();
    inst.want_pair = (push_w == 2);
    NewOffer(inst);
    inst_.push_back(inst);
  }

  // A new group, one or two lanes wide, with payload values that never repeat
  // within an instance so a swapped lane cannot compare equal by accident.
  void NewOffer(Instance& inst) {
    inst.offer.clear();
    const unsigned lanes =
        (inst.push_w == 1) ? 1u : (inst.want_pair ? 2u : 1u);
    for (unsigned i = 0; i < lanes; ++i) {
      Lane lane;
      lane.pc = inst.next_pc++;
      lane.len = static_cast<uint8_t>(inst.rng.Below(8));
      lane.bits = static_cast<uint32_t>(inst.rng.Next());
      lane.ctl = RandomCtl(inst.rng);
      inst.offer.push_back(lane);
    }
  }

  void SetInputs(Instance& inst, const Ctrl& c, bool rst) {
    const Pins& p = inst.pins;
    *p.push_valid = (!rst && c.push_valid) ? 1 : 0;
    *p.pop_count = rst ? 0 : c.pop_count;
    *p.purge = (!rst && c.purge) ? 1 : 0;
    *p.hold = (!rst && c.hold) ? 1 : 0;
    *p.push_count = static_cast<uint8_t>(inst.offer.size());
    for (unsigned lane = 0; lane < inst.push_w; ++lane) {
      const Lane* l = (lane < inst.offer.size()) ? &inst.offer[lane] : nullptr;
      if (p.pc[lane]) *p.pc[lane] = l ? l->pc : 0;
      if (p.len[lane]) *p.len[lane] = l ? l->len : 0;
      if (p.bits[lane]) *p.bits[lane] = l ? l->bits : 0;
      if (p.ctl[lane]) {
        Ctl zero{};
        *p.ctl[lane] = l ? l->ctl : zero;
      }
    }
  }

  void Observe(Instance& inst, bool rst) {
    const Pins& p = inst.pins;
    const bool push_valid = *p.push_valid != 0;
    const unsigned push_count = *p.push_count;
    const unsigned pop_count = *p.pop_count;
    const bool push_ready = *p.push_ready != 0;
    const bool purge = *p.purge != 0;
    const bool hold = *p.hold != 0;

    const bool out0_valid = *p.out0_valid != 0;
    const bool out1_valid = *p.out1_valid != 0;
    const unsigned count = *p.count;
    const bool full = *p.full != 0;

    const size_t occ = inst.items.size();

    // --- ready: a whole group must fit after this cycle's pop -------------
    // Written with the model's own arithmetic, not the DUT's expression: the
    // pop is clamped to the occupancy first, then the group is tested against
    // the room the pop leaves.
    const unsigned pop_n = (pop_count <= occ) ? pop_count : (unsigned)occ;
    const unsigned room = inst.depth - (unsigned)(occ - pop_n);
    Expect(inst.name, "push_ready", push_count <= room, push_ready);

    // --- occupancy and full ------------------------------------------------
    Expect(inst.name, "count", occ, count);
    Expect(inst.name, "full", occ == inst.depth, full);

    // --- presented entries -------------------------------------------------
    Expect(inst.name, "out0_valid", occ >= 1, out0_valid);
    if (occ >= 1) {
      const Lane& e = inst.items.front();
      Expect(inst.name, "out0_pc", e.pc, *p.out0_pc);
      Expect(inst.name, "out0_len", e.len, *p.out0_len);
      Expect(inst.name, "out0_bits", e.bits, *p.out0_bits);
      Expect(inst.name, "out0_ctl", e.ctl == *p.out0_ctl, true);
    }
    Expect(inst.name, "out1_valid", occ >= 2, out1_valid);
    if (occ >= 2) {
      const Lane& e = inst.items[1];
      Expect(inst.name, "out1_pc", e.pc, *p.out1_pc);
      Expect(inst.name, "out1_len", e.len, *p.out1_len);
      Expect(inst.name, "out1_bits", e.bits, *p.out1_bits);
      Expect(inst.name, "out1_ctl", e.ctl == *p.out1_ctl, true);
    }

    // --- coverage ----------------------------------------------------------
    if (occ == inst.depth) {
      inst.saw_full = true;
      ++inst.full_cycles;
    }
    if (occ == 0) {
      inst.saw_empty = true;
      ++inst.empty_cycles;
    }
    if (out1_valid) {
      inst.saw_out1 = true;
      ++inst.out1_cycles;
    }
    if (hold) {
      inst.saw_hold = true;
      ++inst.hold_cycles;
    }
    if (purge) inst.saw_purge = true;

    // --- whole-group handshake --------------------------------------------
    // A push lands only when it is valid and ready, and neither purge nor hold
    // can let it land. A group that is offered but not ready is refused whole.
    const bool accepted = push_valid && push_ready && !purge && !hold && !rst;
    if (push_valid && !push_ready && !purge && !hold && !rst) {
      if (!inst.refused_pending) {
        inst.refused_pending = true;
        inst.refused_offer = inst.offer;
      }
    }
    if (accepted && inst.refused_pending) {
      // The group that was refused must be the group that is now taken, lane
      // for lane, in order.
      Require(inst.offer.size() == inst.refused_offer.size(), inst.name,
              "refused group kept its lane count");
      const size_t n =
          inst.offer.size() < inst.refused_offer.size()
              ? inst.offer.size()
              : inst.refused_offer.size();
      for (size_t k = 0; k < n; ++k) {
        const Lane& now = inst.offer[k];
        const Lane& was = inst.refused_offer[k];
        Expect(inst.name, "refused lane pc preserved", was.pc, now.pc);
        Expect(inst.name, "refused lane len preserved", was.len, now.len);
        Expect(inst.name, "refused lane bits preserved", was.bits, now.bits);
        Expect(inst.name, "refused lane ctl preserved",
               was.ctl == now.ctl, true);
      }
      inst.saw_refuse_then_accept = true;
      inst.refused_pending = false;
      inst.refused_offer.clear();
    }

    // --- advance the shadow model to the next cycle ------------------------
    if (rst) {
      // Synchronous reset discards whatever was held. Those lanes are the
      // "purged" term of the conservation invariant -- nothing else observes
      // them.
      inst.purged += occ;
      inst.items.clear();
      inst.refused_pending = false;
      inst.refused_offer.clear();
    } else if (purge) {
      inst.purged += occ;
      inst.items.clear();
      inst.refused_pending = false;
      inst.refused_offer.clear();
      NewOffer(inst);
    } else if (!hold) {
      for (unsigned k = 0; k < pop_n; ++k) {
        inst.emitted++;
        inst.items.pop_front();
      }
      if (accepted) {
        for (const Lane& l : inst.offer) inst.items.push_back(l);
        inst.accepted += inst.offer.size();
        if (inst.offer.size() == 2) {
          inst.saw_group2 = true;
        } else if (inst.push_w == 1) {
          inst.saw_group1 = true;
        }
        NewOffer(inst);
      }
    }

    CheckConservation(inst);
  }

  void CheckConservation(const Instance& inst) {
    const uint64_t held = inst.items.size();
    Expect(inst.name, "conservation accepted == emitted + occupancy + purged",
           inst.accepted, inst.emitted + held + inst.purged);
  }

  // Every check funnels through here so one run reports every distinct failure
  // it saw, while `Mismatch` still records the first for result.json.
  void Expect(const char* inst, const char* what, uint64_t expect,
              uint64_t actual) {
    ++checks_;
    if (expect == actual) return;
    ++failures_;
    std::ostringstream where;
    where << inst << '.' << what << " (cycle " << cycles_ << ')';
    if (failures_ == 1) {
      rep_.Mismatch(where.str(), mosaic::Hex(expect), mosaic::Hex(actual));
    } else if (failures_ <= kMaxReports) {
      std::fprintf(stderr, "CHECK FAILED: %s: expected %s, got %s\n",
                   where.str().c_str(), mosaic::Hex(expect).c_str(),
                   mosaic::Hex(actual).c_str());
    }
  }

  void Require(bool ok, const char* inst, const char* what) {
    ++checks_;
    if (ok) return;
    ++failures_;
    std::ostringstream where;
    where << inst << '.' << what << " (cycle " << cycles_ << ')';
    if (failures_ == 1) {
      rep_.Mismatch(where.str(), "holds", "violated");
    } else if (failures_ <= kMaxReports) {
      std::fprintf(stderr, "CHECK FAILED: %s: invariant violated\n",
                   where.str().c_str());
    }
  }

  mosaic::Reporter& rep_;
  Vmosaic_idec_queue_tb* top_;
  std::vector<Instance> inst_;
  mosaic::ClockDriver clock_;
  mosaic::Rng ctl_rng_{1};
  uint64_t max_cycles_ = 100000;
  uint64_t cycles_ = 0;
  uint64_t failures_ = 0;
  int checks_ = 0;
  uint64_t reset_cycles_ = 0;
  int reset_remaining_ = kResetCycles;
};

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &opt, &error)) {
    std::fprintf(stderr,
                 "usage: %s --case <id> [--out <dir>] [--seed <n>] "
                 "[--max-cycles <n>] [--verbose]\n%s\n",
                 argv[0], error.c_str());
    return mosaic::kExitUsage;
  }

  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(opt,
                       std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_idec_queue_tb* top = new Vmosaic_idec_queue_tb;

  Bench bench(opt, rep, top);
  bool aborted = false;

  auto out_of_cycles = [&]() {
    if (!aborted && bench.Exceeded()) {
      aborted = true;
    }
    return aborted;
  };

  // ---- phase 1: power-on reset -------------------------------------------
  while (bench.Resetting() && !out_of_cycles()) bench.Step(Bench::Idle());
  if (!aborted) {
    bench.Step(Bench::Idle());
    bench.CheckClean("after reset: no stale valid, count zero");
  }

  // ---- phase 2: fill every depth to full ---------------------------------
  bench.FillUntilFull();
  if (!aborted) bench.CheckFull("filled: count == DEPTH, full high");

  // ---- phase 3: a refused group is later accepted whole -------------------
  if (!aborted) bench.RefuseThenAccept();

  // ---- phase 4: drain -----------------------------------------------------
  bench.DrainAll();
  if (!aborted) bench.CheckEmpty("drained: count zero, nothing presented");

  // ---- phase 5: purge drops everything and beats a simultaneous push ------
  if (!aborted) bench.PurgeDirected();

  // ---- phase 6: hold freezes occupancy and both presented entries ---------
  if (!aborted) bench.HoldDirected();
  bench.DrainAll();

  // ---- phase 7: randomised stimulus with resets inside --------------------
  bench.RandomPhase();

  // ---- phase 8: final drain and conservation ------------------------------
  bench.DrainAll();
  if (!aborted) bench.CheckEmpty("final drain leaves every instance empty");

  bench.ReportCoverage();
  top->final();
  delete top;

  if (aborted) {
    std::string reason =
        "exceeded --max-cycles=" + std::to_string(opt.max_cycles);
    std::fprintf(stderr, "ABORT: %s\n", reason.c_str());
    return rep.Finish("FAIL", reason);
  }
  if (bench.failures() > 0) {
    std::string detail = std::to_string(bench.failures()) + " failed of " +
                         std::to_string(bench.checks()) + " checks over " +
                         std::to_string(bench.cycles()) + " cycles";
    return rep.Finish("FAIL", detail);
  }

  std::string detail = std::to_string(bench.checks()) + " checks over " +
                       std::to_string(bench.cycles()) + " cycles, " +
                       std::to_string(bench.reset_cycles()) + " reset cycles";
  return rep.Finish("PASS", detail);
}
