// Shared completion-path environment for the WB arbiter cases (I-026 and its
// arity-matrix companion).
//
// The environment is the thing that makes the arbiter case honest, and it is
// the same environment at every arity, so it lives here once and both drivers
// use it:
//
//   * rename is modelled from its documented rule (accept iff the (tag,
//     generation) is the current owner and has not been written; otherwise
//     stale, or duplicate if the current owner has already written). It is *not*
//     read out of mosaic_rename.sv, which these cases do not compile.
//   * the ROB is modelled from its documented rule (an identity is live until
//     its macro is discarded; a second completion of a live identity is a
//     duplicate).
//   * the register file is not modelled at all: the value is read back out of
//     the elaborated `mosaic_prf` through its read ports with the matching
//     (tag, generation), which is the only evidence that "the value is durable"
//     that is not a restatement of the arbiter's own write port.
//
// The driver-facing port shape is abstracted behind `Ports`, one bundle of
// pointers to one instance's Verilator arrays. The registered case binds it
// straight from the single-pair top; the arity matrix binds one bundle per
// elaborated instance, so the exact same Harness, phases and standing
// invariants run at every completion-source arity.
#ifndef MOSAIC_WB_ENV_H_
#define MOSAIC_WB_ENV_H_

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <map>
#include <set>
#include <string>
#include <vector>

#include "sim_common.h"

namespace wb {

// Thrown on the first failed check, so the report names one defect rather than a
// thousand consequences of it.
struct Failure {
  std::string what;
};

[[noreturn]] inline void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

inline void Require(bool condition, const std::string& where, const std::string& detail) {
  if (!condition) Fail(where, detail);
}

inline std::string Bool(bool value) { return value ? "1" : "0"; }

inline std::string At(const std::string& where, uint64_t cycle) {
  return where + ": cycle " + std::to_string(cycle);
}

inline uint32_t Mask(uint32_t value, uint32_t width) {
  return (width >= 32) ? value : (value & ((1u << width) - 1u));
}

// ------------------------------------------------------------------ an event
// One completion, as a producer presents it. This mirrors mosaic_uop_pkg::
// wb_event_t, but only the fields the completion path acts on -- the exception
// payload's cause/tval are carried as zeros by the wrapper and are not checked
// here because the arbiter does not act on them.
struct Event {
  uint32_t rob_index = 0;
  uint32_t rob_gen = 0;
  uint32_t uop_index = 0;
  uint32_t tag = 0;
  uint32_t gen = 0;  // the 8-bit PRF generation
  bool x0 = false;
  bool value_valid = false;
  uint64_t value = 0;
  bool exc_valid = false;
  bool is_store = false;
  bool is_load = false;
};

inline std::string Describe(const Event& e) {
  char buf[256];
  std::snprintf(buf, sizeof(buf),
                "[id=%u.0x%x.%u tag=%u gen=%u x0=%d vv=%d val=0x%llx exc=%d "
                "st=%d ld=%d]",
                e.rob_index, e.rob_gen, e.uop_index, e.tag, e.gen, e.x0,
                e.value_valid, static_cast<unsigned long long>(e.value),
                e.exc_valid, e.is_store, e.is_load);
  return buf;
}

// ------------------------------------------------------------ rename's rule
//
// The writeback rule as mosaic_rename.sv documents it, nothing more: a tag owns
// one generation at a time, and a generation of a tag is written at most once.
// The arbiter offers the low bits of the destination generation (the width
// rename's allocation counter carries), so the model keys on exactly what is
// offered.
class RenameModel {
 public:
  struct Answer {
    bool accepted = false;
    bool stale = false;
    bool duplicate = false;
  };

  // Declare `tag`'s current assigned generation. A tag that has not been
  // declared owns nothing, and any offer naming it is stale. A tag owns exactly
  // one generation at a time, so allocating a *different* generation to the tag
  // starts the "already written" state clean -- which is what lets the numeric
  // generation value be reused after the allocation counter wraps.
  void Assign(uint32_t tag, uint32_t gen) {
    State& s = state_[tag];
    if (!s.assigned || s.gen != gen) s.written.clear();
    s.assigned = true;
    s.gen = gen;
  }

  Answer Query(bool valid, uint32_t tag, uint32_t gen) const {
    Answer a;
    if (!valid) return a;
    auto it = state_.find(tag);
    if (it == state_.end() || !it->second.assigned || it->second.gen != gen) {
      a.stale = true;
      return a;
    }
    if (it->second.written.count(gen) != 0) {
      a.duplicate = true;
      return a;
    }
    a.accepted = true;
    return a;
  }

  // A writeback the arbiter offered *and* this model accepted has happened.
  void Commit(uint32_t tag, uint32_t gen) { state_[tag].written.insert(gen); }

 private:
  struct State {
    bool assigned = false;
    uint32_t gen = 0;
    std::set<uint32_t> written;
  };
  std::map<uint32_t, State> state_;
};

// ---------------------------------------------------------------- ROB's rule
//
// The identity of a live macro. The arbiter only needs "is this identity still
// live": a completion of a discarded macro must not reach a register file.
class RobModel {
 public:
  struct Answer {
    bool accepted = false;
    bool duplicate = false;
    bool stale = false;
    bool bad_uop = false;
  };

  struct Key {
    uint32_t index, gen, uop;
    bool operator<(const Key& o) const {
      if (index != o.index) return index < o.index;
      if (gen != o.gen) return gen < o.gen;
      return uop < o.uop;
    }
  };

  // Insert if absent. A producer re-offering an identity the ROB has already
  // completed must stay "done": the identity of a macro is unique, so a second
  // completion of it is a duplicate, not a fresh arrival.
  void DeclareLive(const Event& e) {
    live_.emplace(Key{e.rob_index, e.rob_gen, e.uop_index}, false);
  }

  void DeclareDead(const Event& e) { live_.erase(Key{e.rob_index, e.rob_gen, e.uop_index}); }

  Answer Query(bool valid, uint32_t index, uint32_t gen, uint32_t uop) const {
    Answer a;
    if (!valid) return a;
    auto it = live_.find(Key{index, gen, uop});
    if (it == live_.end()) {
      a.stale = true;
      return a;
    }
    if (it->second) {
      a.duplicate = true;
      return a;
    }
    a.accepted = true;
    return a;
  }

  // The arbiter published this identity and this model accepted it: the macro
  // has now completed once.
  void Commit(bool valid, uint32_t index, uint32_t gen, uint32_t uop, bool accepted) {
    if (!valid || !accepted) return;
    auto it = live_.find(Key{index, gen, uop});
    if (it != live_.end()) it->second = true;
  }

 private:
  std::map<Key, bool> live_;  // key -> already completed
};

// ---------------------------------------------------------------- the tally
struct Tally {
  uint64_t offered = 0;
  uint64_t published = 0;
  uint64_t written = 0;
  uint64_t wakeups = 0;
  uint64_t stale = 0;
  uint64_t duplicate = 0;
  uint64_t rob_stale = 0;
  uint64_t rob_duplicate = 0;
  uint64_t rob_ok = 0;
  uint64_t rob_bad = 0;
  uint64_t drops = 0;
  uint64_t wide_gen = 0;
  uint64_t stores = 0;
  uint64_t loads = 0;
  uint64_t collisions = 0;  // observed from the DUT, monotone
  // For the end-of-run conservation identity: a publication either carries no
  // destination at all, or it carries one and is written, stale, duplicate, or
  // refused for some other reason (a dead identity).
  uint64_t nodst = 0;
  uint64_t refused_dst = 0;
};

// ------------------------------------------------------------------ ports
// One bundle of pointers to one instance's driver-facing Verilator arrays.
// Per-source fields are [source]; per-bank fields are [bank 0..3]; the
// ready-table query keeps its own three slots, exactly as the DUT port does.
// The drivers fill this from their own top (single pair, or one matrix slot),
// so the Harness below has no idea which shape elaborated around it.
struct Ports {
  // per-source producer transport
  CData* wb_valid = nullptr;
  IData* rob_index = nullptr;
  IData* rob_gen = nullptr;
  IData* uop_index = nullptr;
  IData* tag = nullptr;
  IData* gen = nullptr;
  CData* x0 = nullptr;
  CData* value_valid = nullptr;
  QData* value = nullptr;
  CData* exc_valid = nullptr;
  CData* is_store = nullptr;
  CData* is_load = nullptr;
  CData* ready = nullptr;

  // driven answers
  CData* ren_accepted = nullptr;
  CData* ren_stale = nullptr;
  CData* ren_duplicate = nullptr;
  CData* rob_accepted = nullptr;
  CData* rob_duplicate = nullptr;
  CData* rob_stale = nullptr;
  CData* rob_bad_uop = nullptr;

  // ready-table query (three slots, preserved arity)
  CData* q_valid = nullptr;
  IData* q_tag[3] = {nullptr, nullptr, nullptr};
  IData* q_gen[3] = {nullptr, nullptr, nullptr};
  CData* q_written = nullptr;

  // durable value stash (retire)
  IData* stash_rd = nullptr;
  CData* stash_valid = nullptr;
  QData* stash_value = nullptr;

  // register-file read request/response, per bank slot
  CData* prf_rd_valid = nullptr;
  IData* prf_rd_tag[4] = {};
  IData* prf_rd_gen[4] = {};
  CData* prf_rsp_valid = nullptr;
  IData* prf_rsp_tag[4] = {};
  IData* prf_rsp_gen[4] = {};
  QData* prf_rsp_data[4] = {};
  CData* prf_rsp_gen_mismatch = nullptr;
  CData* prf_rsp_never_written = nullptr;

  // arbiter write-port presentation, per bank
  CData* prf_wr_en[4] = {};
  CData* prf_wr_gen_valid[4] = {};
  IData* prf_wr_tag[4] = {};
  IData* prf_wr_gen[4] = {};
  QData* prf_wr_data[4] = {};

  // publication and wakeup
  CData* ren_wb_valid = nullptr;
  IData* ren_wb_tag = nullptr;
  IData* ren_wb_gen = nullptr;
  CData* rob_cmp_valid = nullptr;
  IData* rob_cmp_index = nullptr;
  IData* rob_cmp_gen = nullptr;
  IData* rob_cmp_uop = nullptr;
  CData* rob_cmp_exc = nullptr;
  CData* wu_valid = nullptr;
  IData* wu_tag = nullptr;
  IData* wu_gen = nullptr;
  QData* wu_val = nullptr;
  CData* pub_valid = nullptr;
  IData* pub_index = nullptr;
  IData* pub_gen = nullptr;
  QData* pub_value = nullptr;

  // counters
  IData* ctr_wr = nullptr;
  IData* ctr_wake = nullptr;
  IData* ctr_stale = nullptr;
  IData* ctr_dup = nullptr;
  IData* ctr_rob_stale = nullptr;
  IData* ctr_rob_dup = nullptr;
  IData* ctr_rob_ok = nullptr;
  IData* ctr_collision = nullptr;
  IData* ctr_drop = nullptr;
  IData* ctr_pub = nullptr;
  IData* ctr_wide_gen = nullptr;
  IData* ctr_rob_bad = nullptr;
  IData* ctr_store = nullptr;
  IData* ctr_load = nullptr;
};

// The exported geometry every WB top publishes, and the contract relationship
// check the registered case has always run on it. Runs once per top, before any
// instance is driven, so no driver can silently assume a different profile than
// the DUTs were built with.
struct Geometry {
  uint32_t banks = 0;
  uint32_t prf_entries = 0;
  uint32_t tag_w = 0;
  uint32_t pgen_w = 0;
  uint32_t igen_w = 0;
  uint32_t xlen = 0;
  uint32_t rob_entries = 0;
  uint32_t rob_index_w = 0;
  uint32_t rob_gen_w = 0;
  uint32_t uop_w = 0;
};

template <typename Top>
Geometry CheckGeometry(Top& dut) {
  dut.clk = 0;
  dut.rst = 0;
  dut.eval();

  Geometry g;
  g.banks = dut.o_banks_o;
  g.prf_entries = dut.o_prf_entries_o;
  g.tag_w = dut.o_prf_tag_w_o;
  g.pgen_w = dut.o_prf_gen_w_o;
  g.igen_w = dut.o_igen_w_o;
  g.xlen = dut.o_xlen_o;
  g.rob_entries = dut.o_rob_entries_o;
  g.rob_index_w = dut.o_rob_index_w_o;
  g.rob_gen_w = dut.o_rob_gen_w_o;
  g.uop_w = dut.o_uop_w_o;

  Require(g.tag_w > 0 && g.tag_w <= 32 && g.pgen_w > 0 && g.pgen_w <= 32 &&
              g.igen_w > 0 && g.igen_w <= 32,
          "geometry", "a driver-facing identity field is wider than the interface");
  Require(g.prf_entries > 0 && g.prf_entries <= (1u << g.tag_w), "geometry",
          "the PRF entry count does not fit the tag width");
  // The rename/ready-table generation is the tag-allocation generation, i.e.
  // clog2(entries). Asserting the relationship keeps this honest under a
  // geometry change.
  uint32_t clog = 1;
  while ((1u << clog) < g.prf_entries) clog++;
  Require(g.igen_w == clog, "geometry",
          "the rename generation must be clog2(int_prf_entries) = " +
              std::to_string(clog) + ", the DUT reports " + std::to_string(g.igen_w));
  Require(g.rob_entries == (1u << g.rob_index_w), "geometry",
          "the ROB index does not span the entry count");
  Require(g.rob_gen_w >= g.rob_index_w && g.uop_w > 0, "geometry",
          "a ROB identity field is too narrow");
  return g;
}

// ------------------------------------------------------------------ harness
template <typename Top>
class Harness {
 public:
  Harness(Top* top, const Ports& ports, mosaic::ClockDriver* clk,
          uint32_t sources, uint32_t used_ports, uint64_t max_cycles)
      : top_(top), p_(ports), clk_(clk), max_cycles_(max_cycles),
        sources_(sources), used_ports_(used_ports) {
    held_.resize(used_ports_);
  }

  // Only the widths the comparison actually folds into a mask are kept: the tag
  // and generation widths the driver does not need to re-derive are checked in
  // CheckGeometry() against their contract relationship instead of being stored.
  void Configure(uint32_t banks, uint32_t pgen_w, uint32_t igen_w, uint32_t lanes) {
    banks_ = banks;
    pgen_w_ = pgen_w;
    igen_w_ = igen_w;
    lanes_ = lanes;
  }

  void Phase(const std::string& name) { phase_ = name; }

  // Reset the DUT and every model, so no phase can pass on state the previous
  // one left behind. `totals_` is deliberately *not* reset: it is the run's
  // running count.
  void Fresh(int cycles = 4) {
    for (int i = 0; i < cycles; i++) Cycle(/*rst=*/true);
    rename_ = RenameModel();
    rob_ = RobModel();
    for (Held& h : held_) h = Held{};
    for (bool& seen : banks_seen_) seen = false;
    last_wu_ = Wakeup{};
    inflight_.clear();
    exp_ = Tally();
    prev_collision_ = 0;
  }

  RenameModel& Rename() { return rename_; }
  RobModel& Rob() { return rob_; }
  const Tally& Totals() const { return totals_; }
  uint64_t comparisons() const { return comparisons_; }
  uint64_t cycles() const { return cycles_; }
  uint32_t sources() const { return sources_; }
  uint32_t used_ports() const { return used_ports_; }

  // Offer `e` on producer `port`. The producer holds it until the arbiter takes
  // it, exactly as the interface contract requires.
  void Offer(int port, const Event& e) {
    Require(port >= 0 && port < static_cast<int>(used_ports_), phase_,
            "bad producer port " + std::to_string(port));
    Require(!held_[static_cast<uint32_t>(port)].valid, phase_,
            "producer " + std::to_string(port) + " already holds a completion");
    // Every identity a phase offers must be one the ROB considers live until the
    // phase says otherwise.
    rob_.DeclareLive(e);
    held_[static_cast<uint32_t>(port)].valid = true;
    held_[static_cast<uint32_t>(port)].ev = e;
  }

  // Run until the arbiter has consumed every offered completion *and* one more
  // quiet cycle proves nothing is left to publish. The guard is the conservation
  // identity stated as a bound: a completion the arbiter took (`prod_ready` was
  // high) must be published within a few cycles, never dropped.
  void Drain(uint64_t limit = 64) {
    uint64_t guard = 0;
    while (AnyHeld() || !inflight_.empty()) {
      Cycle(/*rst=*/false);
      Require(++guard <= limit, At(phase_, cycles_),
              "a completion was taken but never published within " +
                  std::to_string(limit) + " cycles: offered != published");
    }
    Cycle(/*rst=*/false);  // quiet: must publish nothing
  }

  bool AnyHeld() const {
    for (const Held& h : held_) {
      if (h.valid) return true;
    }
    return false;
  }

  bool Holding(int port) const {
    return port >= 0 && port < static_cast<int>(used_ports_) &&
           held_[static_cast<uint32_t>(port)].valid;
  }

  // The wakeup the arbiter presented during the most recent Cycle(), sampled
  // *before* the edge, so it is exactly the value a consumer would have latched
  // in that cycle rather than the state the edge left behind.
  struct Wakeup {
    bool valid = false;
    uint32_t tag = 0;
    uint32_t gen = 0;
    uint64_t value = 0;
  };
  const Wakeup& LastWakeup() const { return last_wu_; }

  // Which of the register file's banks have taken a write this phase. Reset by
  // Fresh(); the all-banks phase asserts every bank is covered.
  bool BankSeen(uint32_t bank) const { return bank < 4 && banks_seen_[bank]; }

  // --- one cycle: drive, settle the combinational answers, compare, edge -----
  void Cycle(bool rst) {
    if (cycles_ >= max_cycles_) {
      Fail(phase_, "max-cycles (" + std::to_string(max_cycles_) +
                       ") exhausted before the phase finished");
    }

    // Stage 1: everything the arbiter reads that is *not* an answer.
    DriveInputs(rst);
    top_->eval();

    // Stage 2: settle ROB liveness before rename's writeback answer. The ROB
    // query does not depend on rename, but a dead ROB owner must suppress the
    // rename offer before the destination's readiness can be updated.
    const Answers initial = ComputeAnswers();
    DriveAnswers(initial);
    top_->eval();
    const Answers ans = ComputeAnswers();
    DriveAnswers(ans);
    top_->eval();

    // The wakeup is combinational in the cycle it is published, so it must be
    // sampled here, before the edge, to be the value a consumer latches.
    last_wu_.valid = *p_.wu_valid != 0;
    last_wu_.tag = *p_.wu_tag;
    last_wu_.gen = *p_.wu_gen;
    last_wu_.value = *p_.wu_val;

    if (!rst) {
      Check(ans);
      Apply(ans);
    }

    top_->clk = 1;
    top_->eval();
    clk_->Tick();
    top_->clk = 0;
    top_->eval();
    ++cycles_;
  }

  // ------------------------------------------------------------- read probes
  struct PrfRead {
    bool valid = false;
    bool mismatch = false;
    bool never_written = false;
    uint32_t tag = 0;
    uint32_t gen = 0;
    uint64_t data = 0;
  };

  // Read `tag`/`gen` back out of the register file through slot 0. One slot is
  // enough: with a single demand there is no bank conflict, and the response is
  // combinational in the cycle it is offered.
  PrfRead PrfProbe(uint32_t tag, uint32_t gen) {
    SetReadPort(0, tag, gen);
    top_->eval();
    PrfRead r;
    r.valid = (*p_.prf_rsp_valid & 1) != 0;
    r.mismatch = (*p_.prf_rsp_gen_mismatch & 1) != 0;
    r.never_written = (*p_.prf_rsp_never_written & 1) != 0;
    r.tag = *p_.prf_rsp_tag[0];
    r.gen = *p_.prf_rsp_gen[0];
    r.data = *p_.prf_rsp_data[0];
    ClearReadPorts();
    top_->eval();
    return r;
  }

  struct StashRead {
    bool valid = false;
    uint64_t value = 0;
  };

  StashRead StashProbe(uint32_t index) {
    const uint32_t lane = index % lanes_;
    p_.stash_rd[lane] = index;
    top_->eval();
    StashRead r;
    r.valid = p_.stash_valid[lane] != 0;
    r.value = p_.stash_value[lane];
    p_.stash_rd[lane] = 0;
    top_->eval();
    return r;
  }

  // Ask the ready table two of its slots at once. `q_written[s]` is bit s.
  uint32_t QProbe(uint32_t tag0, uint32_t gen0, bool valid0, uint32_t tag1,
                  uint32_t gen1, bool valid1) {
    *p_.q_valid = static_cast<CData>((valid0 ? 1u : 0u) | (valid1 ? 2u : 0u));
    *p_.q_tag[0] = tag0;
    *p_.q_tag[1] = tag1;
    *p_.q_gen[0] = gen0;
    *p_.q_gen[1] = gen1;
    *p_.q_tag[2] = 0;
    *p_.q_gen[2] = 0;
    top_->eval();
    const uint32_t written = *p_.q_written;
    *p_.q_valid = 0;
    *p_.q_tag[0] = 0;
    *p_.q_tag[1] = 0;
    *p_.q_tag[2] = 0;
    *p_.q_gen[0] = 0;
    *p_.q_gen[1] = 0;
    *p_.q_gen[2] = 0;
    top_->eval();
    return written;
  }

 private:
  struct Held {
    bool valid = false;
    Event ev;
  };

  struct Answers {
    RenameModel::Answer ren;
    RobModel::Answer rob;
  };

  // --------------------------------------------------------------- driving
  void SetReadPort(int slot, uint32_t tag, uint32_t gen) {
    ClearReadPorts();
    *p_.prf_rd_valid = static_cast<CData>(1u << slot);
    *p_.prf_rd_tag[slot] = tag;
    *p_.prf_rd_gen[slot] = gen;
  }

  void ClearReadPorts() {
    *p_.prf_rd_valid = 0;
    for (int slot = 0; slot < 4; slot++) {
      *p_.prf_rd_tag[slot] = 0;
      *p_.prf_rd_gen[slot] = 0;
    }
  }

  void DrivePort(uint32_t port, bool valid, const Event& e) {
    p_.wb_valid[port] = valid ? 1 : 0;
    p_.rob_index[port] = e.rob_index;
    p_.rob_gen[port] = e.rob_gen;
    p_.uop_index[port] = e.uop_index;
    p_.tag[port] = e.tag;
    p_.gen[port] = e.gen;
    p_.x0[port] = e.x0 ? 1 : 0;
    p_.value_valid[port] = e.value_valid ? 1 : 0;
    p_.value[port] = e.value;
    p_.exc_valid[port] = e.exc_valid ? 1 : 0;
    p_.is_store[port] = e.is_store ? 1 : 0;
    p_.is_load[port] = e.is_load ? 1 : 0;
  }

  void DriveInputs(bool rst) {
    top_->clk = 0;
    top_->rst = rst ? 1 : 0;

    for (uint32_t s = 0; s < sources_; s++) {
      if (s < used_ports_ && held_[s].valid) {
        DrivePort(s, true, held_[s].ev);
      } else {
        DrivePort(s, false, Event{});
      }
    }

    *p_.ren_accepted = 0;
    *p_.ren_stale = 0;
    *p_.ren_duplicate = 0;
    *p_.rob_accepted = 0;
    *p_.rob_duplicate = 0;
    *p_.rob_stale = 0;
    *p_.rob_bad_uop = 0;

    *p_.q_valid = 0;
    for (int slot = 0; slot < 3; slot++) {
      *p_.q_tag[slot] = 0;
      *p_.q_gen[slot] = 0;
    }
    for (uint32_t lane = 0; lane < lanes_; lane++) p_.stash_rd[lane] = 0;
    ClearReadPorts();
  }

  void DriveAnswers(const Answers& a) {
    *p_.ren_accepted = a.ren.accepted ? 1 : 0;
    *p_.ren_stale = a.ren.stale ? 1 : 0;
    *p_.ren_duplicate = a.ren.duplicate ? 1 : 0;
    *p_.rob_accepted = a.rob.accepted ? 1 : 0;
    *p_.rob_duplicate = a.rob.duplicate ? 1 : 0;
    *p_.rob_stale = a.rob.stale ? 1 : 0;
    *p_.rob_bad_uop = a.rob.bad_uop ? 1 : 0;
  }

  Answers ComputeAnswers() const {
    Answers a;
    a.ren = rename_.Query(*p_.ren_wb_valid != 0, *p_.ren_wb_tag, *p_.ren_wb_gen);
    a.rob = rob_.Query(*p_.rob_cmp_valid != 0, *p_.rob_cmp_index, *p_.rob_cmp_gen,
                       *p_.rob_cmp_uop);
    return a;
  }

  // --------------------------------------------------------------- matching
  const Event* FindInflight(uint32_t index, uint32_t gen, uint32_t uop) const {
    for (const Event& e : inflight_) {
      if (e.rob_index == index && e.rob_gen == gen && e.uop_index == uop) return &e;
    }
    return nullptr;
  }

  bool Ready(int port) const { return p_.ready[port] != 0; }

  // ---------------------------------------------------------------- compare
  void Check(const Answers& ans) {
    const std::string where = At(phase_, clk_->cycle());
    const bool pub = *p_.rob_cmp_valid != 0;

    const Event* ev = nullptr;
    if (pub) {
      ev = FindInflight(*p_.rob_cmp_index, *p_.rob_cmp_gen, *p_.rob_cmp_uop);
      Require(ev != nullptr, where,
              "the arbiter published a completion no producer offered: id=" +
                  std::to_string(*p_.rob_cmp_index) + ".0x" +
                  mosaic::Hex(*p_.rob_cmp_gen, 1) + "." +
                  std::to_string(*p_.rob_cmp_uop));
      Require(*p_.rob_cmp_exc == (ev->exc_valid ? 1 : 0), where,
              "rob_cmp_exc does not match the offered completion " + Describe(*ev));
    }

    const bool dst_ok = pub && ev->value_valid && !ev->x0;
    const bool rob_live = !ans.rob.stale && !ans.rob.bad_uop;
    const bool write_ok = dst_ok && rob_live && ans.ren.accepted;


    // --- 2. never woken before durable --------------------------------------
    // The write port must present exactly the published value, on the tag's home
    // bank, in the very cycle the wakeup is advertised -- and only when rename
    // accepted the completion.
    const uint32_t bank = ev ? (ev->tag % banks_) : 0;
    uint32_t prf_en = 0;
    uint32_t prf_gv = 0;
    for (uint32_t b = 0; b < 4; b++) {
      if (*p_.prf_wr_en[b] != 0) prf_en |= 1u << b;
      if (*p_.prf_wr_gen_valid[b] != 0) prf_gv |= 1u << b;
    }
    const uint32_t want_en = write_ok ? (1u << bank) : 0u;

    Require(prf_en == want_en, where,
            "PRF write port: expected mask " + std::to_string(want_en) + ", got " +
                std::to_string(prf_en) + " (write_ok=" + Bool(write_ok) +
                ", accepted=" + Bool(ans.ren.accepted) + ", rob_live=" + Bool(rob_live) +
                ")" + (pub ? " " + Describe(*ev) : ""));
    Require(prf_gv == want_en, where,
            "PRF wr_gen_valid: expected mask " + std::to_string(want_en) + ", got " +
                std::to_string(prf_gv));
    if (write_ok) {
      const uint32_t tag_b = *p_.prf_wr_tag[bank];
      const uint32_t gen_b = *p_.prf_wr_gen[bank];
      const uint64_t data_b = *p_.prf_wr_data[bank];
      Require(tag_b == ev->tag, where,
              "prf_wr_tag[bank " + std::to_string(bank) + "]: expected " +
                  std::to_string(ev->tag) + ", got " + std::to_string(tag_b) + " " +
                  Describe(*ev));
      Require(gen_b == ev->gen, where,
              "prf_wr_gen[bank " + std::to_string(bank) + "]: expected " +
                  std::to_string(ev->gen) + ", got " + std::to_string(gen_b) + " " +
                  Describe(*ev));
      Require(data_b == ev->value, where,
              "prf_wr_data[bank " + std::to_string(bank) + "]: expected " +
                  mosaic::Hex(ev->value) + ", got " + mosaic::Hex(data_b) + " " +
                  Describe(*ev));
    }
    // Remember which bank took this write, for the all-banks phase.
    if (write_ok && bank < 4) banks_seen_[bank] = true;

    Require(*p_.wu_valid == (write_ok ? 1 : 0), where,
            "wu_valid: expected " + Bool(write_ok) + ", got " +
                Bool(*p_.wu_valid != 0) + " (accepted=" + Bool(ans.ren.accepted) +
                ", rob_live=" + Bool(rob_live) + ")" + (pub ? " " + Describe(*ev) : ""));
    if (write_ok) {
      Require(*p_.wu_tag == ev->tag && *p_.wu_gen == Mask(ev->gen, igen_w_) &&
                  *p_.wu_val == ev->value,
              where, "wakeup payload does not match the write: " + Describe(*ev));
    }
    // A wakeup for a completion rename did not accept is the failure this case
    // exists for; state it directly rather than only through write_ok.
    Require(*p_.wu_valid == 0 || *p_.ren_accepted != 0, where,
            "a wakeup was published for a completion the rename port did not accept" +
                (pub ? " " + Describe(*ev) : ""));
    Require(*p_.wu_valid == 0 || *p_.ren_wb_valid != 0, where,
            "a wakeup was published without a rename writeback offer");

    // No publication means no holding slot is occupied, so every producer must
    // see `prod_ready`. A producer refused while the arbiter has nothing to
    // publish would deadlock the completion path.
    if (!pub) {
      for (uint32_t s = 0; s < used_ports_; s++) {
        Require(p_.ready[s] != 0, where,
                "a producer was refused while nothing was published");
      }
    }

    // --- 3. publication and counters ----------------------------------------
    Require(*p_.pub_valid == (write_ok ? 1 : 0), where,
            "o_pub_valid: expected " + Bool(write_ok) + ", got " +
                Bool(*p_.pub_valid != 0) + (pub ? " " + Describe(*ev) : ""));
    if (*p_.pub_valid != 0) {
      Require(*p_.pub_index == ev->rob_index && *p_.pub_gen == ev->rob_gen &&
                  *p_.pub_value == ev->value,
              where, "o_pub_* does not describe the published completion " + Describe(*ev));
      // The ROB is told exactly the identity that is being published.
      Require(*p_.rob_cmp_index == ev->rob_index && *p_.rob_cmp_gen == ev->rob_gen &&
                  *p_.rob_cmp_uop == ev->uop_index,
              where, "rob_cmp_* does not describe the published completion " + Describe(*ev));
    }

    CheckCounters(where);
  }

  void CheckCounters(const std::string& where) {
    auto eq = [&](const char* name, uint64_t got, uint64_t want) {
      Require(got == want, where, std::string(name) + ": expected " +
                                      std::to_string(want) + ", got " +
                                      std::to_string(got));
    };
    eq("o_wr_ctr", *p_.ctr_wr, exp_.written);
    eq("o_wake_ctr", *p_.ctr_wake, exp_.wakeups);
    eq("o_stale_ctr", *p_.ctr_stale, exp_.stale);
    eq("o_dup_ctr", *p_.ctr_dup, exp_.duplicate);
    eq("o_rob_stale_ctr", *p_.ctr_rob_stale, exp_.rob_stale);
    eq("o_rob_dup_ctr", *p_.ctr_rob_dup, exp_.rob_duplicate);
    eq("o_rob_ok_ctr", *p_.ctr_rob_ok, exp_.rob_ok);
    eq("o_rob_bad_ctr", *p_.ctr_rob_bad, exp_.rob_bad);
    eq("o_drop_ctr", *p_.ctr_drop, exp_.drops);
    eq("o_pub_ctr", *p_.ctr_pub, exp_.published);
    eq("o_wide_gen_ctr", *p_.ctr_wide_gen, exp_.wide_gen);
    eq("o_store_ctr", *p_.ctr_store, exp_.stores);
    eq("o_load_ctr", *p_.ctr_load, exp_.loads);
    Require(*p_.ctr_collision >= prev_collision_, where,
            "o_collision_ctr went backwards: " + std::to_string(prev_collision_) +
                " -> " + std::to_string(*p_.ctr_collision));
    // The collision counter is the one DUT count this driver does not model from
    // its own state -- its value depends on how the arbiter chose to hold the
    // pending set, which is the implementation, not the contract. It is tracked
    // monotonically and its per-phase delta is asserted where the contract names
    // it (two same-bank completions must collide at least once).
    totals_.collisions += *p_.ctr_collision - prev_collision_;
    prev_collision_ = *p_.ctr_collision;
    ++comparisons_;
  }

  // ------------------------------------------------------------------ apply
  void Apply(const Answers& ans) {
    const bool pub = *p_.rob_cmp_valid != 0;
    const uint32_t pidx = *p_.rob_cmp_index;
    const uint32_t pgen = *p_.rob_cmp_gen;
    const uint32_t puop = *p_.rob_cmp_uop;

    const Event* ev = nullptr;
    if (pub) {
      ev = FindInflight(pidx, pgen, puop);
      if (ev != nullptr) {
        const bool dst_ok = ev->value_valid && !ev->x0;
        const bool rob_live = !ans.rob.stale && !ans.rob.bad_uop;
        const bool write_ok = dst_ok && rob_live && ans.ren.accepted;
        // Rename consumes an accepted offer independently of the PRF write.
        // Keeping that transition separate exposes a dead-owner offer that
        // would otherwise poison a recycled destination without storing data.
        if (ans.ren.accepted) {
          rename_.Commit(ev->tag, Mask(ev->gen, igen_w_));
        }

        exp_.published++;
        totals_.published++;
        if (ans.rob.stale) { exp_.rob_stale++; totals_.rob_stale++; }
        if (ans.rob.bad_uop) { exp_.rob_bad++; totals_.rob_bad++; }
        if (ans.rob.accepted) { exp_.rob_ok++; totals_.rob_ok++; }
        if (ans.rob.duplicate) { exp_.rob_duplicate++; totals_.rob_duplicate++; }
        if (ev->is_store) { exp_.stores++; totals_.stores++; }
        if (ev->is_load) { exp_.loads++; totals_.loads++; }
        if (dst_ok) {
          if (!write_ok && !ans.ren.stale && !ans.ren.duplicate) {
            exp_.refused_dst++;
            totals_.refused_dst++;
          }
          if (ans.ren.stale) { exp_.stale++; totals_.stale++; }
          if (ans.ren.duplicate) { exp_.duplicate++; totals_.duplicate++; }
          if (Mask(ev->gen, pgen_w_) >= (1u << igen_w_)) {
            exp_.wide_gen++;
            totals_.wide_gen++;
          }
          if (write_ok) {
            exp_.written++;
            exp_.wakeups++;
            totals_.written++;
            totals_.wakeups++;
          } else if (!ans.ren.accepted) {
            exp_.drops++;
            totals_.drops++;
          }
        } else {
          exp_.nodst++;
          totals_.nodst++;
        }
        // Remove the published completion from the in-flight set.
        for (auto it = inflight_.begin(); it != inflight_.end(); ++it) {
          if (it->rob_index == pidx && it->rob_gen == pgen && it->uop_index == puop) {
            inflight_.erase(it);
            break;
          }
        }
      }
    }

    // The ROB learns that the published identity is done, if it accepted it.
    rob_.Commit(pub, pidx, pgen, puop, ans.rob.accepted);

    // A producer whose completion the arbiter took no longer holds it.
    for (uint32_t i = 0; i < used_ports_; i++) {
      if (held_[i].valid && Ready(static_cast<int>(i))) {
        inflight_.push_back(held_[i].ev);
        totals_.offered++;
        held_[i] = Held{};
      }
    }
  }

  Top* top_;
  Ports p_;
  mosaic::ClockDriver* clk_;
  uint64_t max_cycles_;

  uint32_t sources_ = 0;
  uint32_t used_ports_ = 0;

  uint32_t banks_ = 4;
  uint32_t pgen_w_ = 8;
  uint32_t igen_w_ = 7;
  uint32_t lanes_ = 2;

  std::string phase_ = "startup";
  uint64_t cycles_ = 0;
  uint64_t comparisons_ = 0;

  std::vector<Held> held_;
  std::vector<Event> inflight_;

  RenameModel rename_;
  RobModel rob_;

  Tally exp_;      // expected DUT counter values at the start of this cycle
  Tally totals_;   // accumulated over the whole run
  uint64_t prev_collision_ = 0;
  bool banks_seen_[4] = {false, false, false, false};
  Wakeup last_wu_;
};

// ============================================================================
// the phases
// ============================================================================

// A completion with a live value.
inline Event ValueEvent(uint32_t index, uint32_t rob_gen, uint32_t uop, uint32_t tag,
                        uint32_t gen, uint64_t value, bool is_load) {
  Event e;
  e.rob_index = index;
  e.rob_gen = rob_gen;
  e.uop_index = uop;
  e.tag = tag;
  e.gen = gen;
  e.x0 = false;
  e.value_valid = true;
  e.value = value;
  e.is_load = is_load;
  return e;
}

// --------------------------------------------------------- reset-state phase
template <typename Top>
void PhaseResetState(Harness<Top>* h) {
  h->Phase("reset-state");
  h->Fresh();

  // One quiet cycle checks the cold presentation directly: no producer refused,
  // no publication, no wakeup, no register-file write, all counters zero (the
  // standing comparison in Check() compares every one of those).
  h->Cycle(/*rst=*/false);

  // The ready table holds nothing at reset, for any identity.
  const uint32_t written = h->QProbe(0, 0, true, 95, 0, true);
  Require(written == 0, "reset-state",
          "the ready table reports a written entry before any write: " +
              std::to_string(written));
}

// ------------------------------------------ 1. same-bank serialisation
template <typename Top>
void PhaseSameBank(Harness<Top>* h) {
  h->Phase("same-bank-many-producers");
  h->Fresh();

  const Tally before = h->Totals();
  const uint64_t coll_before = h->Totals().collisions;

  // Two destinations in the same bank: the home bank is tag % banks and, for p0,
  // 5 % 4 == 9 % 4 == 1.
  const uint32_t tag_a = 5, tag_b = 9;
  const uint32_t gen_a = 1, gen_b = 2;
  h->Rename().Assign(tag_a, gen_a);
  h->Rename().Assign(tag_b, gen_b);
  Require(tag_a % 4 == tag_b % 4, "same-bank", "the probe tags are not in one bank");

  const Event ea = ValueEvent(/*index=*/0, /*rob_gen=*/0, /*uop=*/0, tag_a, gen_a,
                              0xaaaa0000aaaall, /*is_load=*/true);
  const Event eb = ValueEvent(/*index=*/1, /*rob_gen=*/0, /*uop=*/0, tag_b, gen_b,
                              0xbbbb1111bbbbll, /*is_load=*/true);

  h->Offer(0, ea);  // cluster 0
  h->Offer(1, eb);  // cluster 1

  // One cycle accepts both into the arbiter's holding slots, then Drain publishes
  // one per cycle.
  h->Cycle(/*rst=*/false);
  Require(h->Totals().offered - before.offered == 2, "same-bank",
          "both same-cycle completions were not taken: " +
              std::to_string(h->Totals().offered - before.offered) + " of 2");
  h->Drain();

  const Tally after = h->Totals();
  const uint64_t writes = after.written - before.written;
  const uint64_t wakes = after.wakeups - before.wakeups;
  const uint64_t pubs = after.published - before.published;
  const uint64_t stale = after.stale - before.stale;
  const uint64_t dup = after.duplicate - before.duplicate;

  Require(writes == 2, "same-bank",
          "both completions must reach the PRF, saw " + std::to_string(writes));
  Require(after.offered - before.offered == pubs, "same-bank",
          "offered != published: a completion was lost");
  Require(wakes == 2, "same-bank", "expected two value-visible wakeups");
  Require(stale == 0 && dup == 0, "same-bank",
          "the same-bank phase raised stale/duplicate counts");

  // The collision counter must show the delay that the single rename writeback
  // port forces when two completions share a bank.
  const uint64_t collisions = h->Totals().collisions - coll_before;
  std::printf("  [same-bank] offered=%llu writes=%llu wakeups=%llu collisions=%llu\n",
              static_cast<unsigned long long>(2),
              static_cast<unsigned long long>(writes),
              static_cast<unsigned long long>(wakes),
              static_cast<unsigned long long>(collisions));
  Require(collisions >= 1, "same-bank",
          "two same-bank completions produced no collision: o_collision_ctr delta " +
              std::to_string(collisions));

  // Both values must be durable: read them back out of the register file with
  // their own (tag, generation), and out of the value stash the retire path
  // reads, keyed by the ROB index the completion carried.
  for (const Event& e : {ea, eb}) {
    const typename Harness<Top>::PrfRead r = h->PrfProbe(e.tag, e.gen);
    Require(r.valid && !r.never_written, "same-bank",
            "reading back tag " + std::to_string(e.tag) + " gen " +
                std::to_string(e.gen) + " reports no value");
    Require(!r.mismatch, "same-bank",
            "reading back tag " + std::to_string(e.tag) + " reports a generation "
            "mismatch");
    Require(r.data == e.value, "same-bank",
            "tag " + std::to_string(e.tag) + ": PRF holds " + mosaic::Hex(r.data) +
                ", expected " + mosaic::Hex(e.value));

    const typename Harness<Top>::StashRead s = h->StashProbe(e.rob_index);
    Require(s.valid && s.value == e.value, "same-bank",
            "the value stash at ROB index " + std::to_string(e.rob_index) +
                " does not hold the completion's value: got " + mosaic::Hex(s.value) +
                ", expected " + mosaic::Hex(e.value));
  }
}

// ------------------------------------------------------------- 3. stale result
template <typename Top>
void PhaseStale(Harness<Top>* h) {
  h->Phase("stale-result");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t tag = 20;
  const uint32_t cur_gen = 3;
  h->Rename().Assign(tag, cur_gen);

  // A legitimate write first, so "the PRF content is unchanged" has content to
  // be unchanged from.
  const Event good = ValueEvent(0, 0, 0, tag, cur_gen, 0x1111222233334444ull, true);
  h->Offer(0, good);
  h->Drain();

  const typename Harness<Top>::PrfRead r_good = h->PrfProbe(tag, cur_gen);
  Require(r_good.valid && !r_good.mismatch && r_good.data == good.value, "stale-result",
          "the reference write did not reach the PRF");

  const uint64_t wr_before = h->Totals().written;
  const uint64_t stale_before = h->Totals().stale;
  const uint64_t pubs_before = h->Totals().published;

  // Now a completion for the same tag at a *previous* generation. Rename answers
  // stale; nothing may change.
  const Event stale = ValueEvent(1, 0, 0, tag, cur_gen - 1, 0xdeadbeefdeadbeefull, true);
  h->Offer(0, stale);
  h->Drain();

  Require(h->Totals().stale - stale_before == 1, "stale-result",
          "o_stale_ctr did not advance by exactly one: " +
              std::to_string(h->Totals().stale - stale_before));
  Require(h->Totals().written - wr_before == 0, "stale-result",
          "a stale completion incremented o_wr_ctr");
  Require(h->Totals().published - pubs_before == 1, "stale-result",
          "a stale completion was not offered to the rename/ROB ports");

  // The register file is bit-for-bit what it was.
  const typename Harness<Top>::PrfRead r_after = h->PrfProbe(tag, cur_gen);
  Require(r_after.valid && !r_after.mismatch && r_after.data == good.value &&
              r_after.gen == cur_gen,
          "stale-result", "a stale completion changed the PRF: now holds " +
                              mosaic::Hex(r_after.data));
  // And the stale generation itself was never stored.
  const typename Harness<Top>::PrfRead r_stale = h->PrfProbe(tag, cur_gen - 1);
  Require(r_stale.mismatch || r_stale.never_written, "stale-result",
          "the stale generation appears as a live PRF entry");

  std::printf("  [stale] stale=%llu writes=%llu\n",
              static_cast<unsigned long long>(h->Totals().stale - before.stale),
              static_cast<unsigned long long>(h->Totals().written - before.written));
}

// ------------------------------------------------------------ 4. duplicate
template <typename Top>
void PhaseDuplicate(Harness<Top>* h) {
  h->Phase("duplicate-producer");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t tag = 40;
  const uint32_t gen = 5;
  h->Rename().Assign(tag, gen);

  const Event first = ValueEvent(0, 0, 0, tag, gen, 0x0f0f0f0f0f0f0f0full, true);
  h->Offer(0, first);
  h->Drain();

  const uint64_t wr_after_first = h->Totals().written;
  Require(wr_after_first - before.written == 1, "duplicate-producer",
          "the first producer did not write exactly once");

  // The same (tag, generation) arrives a second time, on the other cluster, with
  // a different value. Rename answers duplicate.
  Event second = first;
  second.value = 0xf0f0f0f0f0f0f0f0ull;
  h->Offer(1, second);
  h->Drain();

  Require(h->Totals().duplicate - before.duplicate == 1, "duplicate-producer",
          "o_dup_ctr did not advance by exactly one: " +
              std::to_string(h->Totals().duplicate - before.duplicate));
  Require(h->Totals().written - before.written == 1, "duplicate-producer",
          "the duplicate incremented o_wr_ctr: writes=" +
              std::to_string(h->Totals().written - before.written));

  // The register file still holds the first value.
  const typename Harness<Top>::PrfRead r = h->PrfProbe(tag, gen);
  Require(r.valid && !r.mismatch && r.data == first.value, "duplicate-producer",
          "the duplicate overwrote the first value: holds " + mosaic::Hex(r.data));

  std::printf("  [duplicate] dup=%llu writes=%llu\n",
              static_cast<unsigned long long>(h->Totals().duplicate - before.duplicate),
              static_cast<unsigned long long>(h->Totals().written - before.written));
}

// --------------------------------------------------- corroboration: dead macro
template <typename Top>
void PhaseRobStale(Harness<Top>* h) {
  h->Phase("rob-dead-identity");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t tag = 7, gen = 2;
  h->Rename().Assign(tag, gen);

  const Event e = ValueEvent(3, 1, 0, tag, gen, 0xcafebabecafebabeull, true);
  h->Offer(0, e);
  h->Cycle(/*rst=*/false);  // the arbiter takes it
  Require(h->Totals().offered - before.offered == 1, "rob-dead-identity",
          "the completion was not taken");
  // The macro is discarded before its value would be published.
  h->Rob().DeclareDead(e);
  h->Drain();

  Require(h->Totals().rob_stale - before.rob_stale == 1, "rob-dead-identity",
          "o_rob_stale_ctr did not advance: " +
              std::to_string(h->Totals().rob_stale - before.rob_stale));
  Require(h->Totals().written - before.written == 0, "rob-dead-identity",
          "a completion of a discarded macro reached the register file");
  const typename Harness<Top>::PrfRead r = h->PrfProbe(tag, gen);
  Require(!r.valid || r.never_written, "rob-dead-identity",
          "a discarded macro's completion is in the register file");

  // Rename rollback can reuse the physical generation while the ROB slot has
  // a new owner. The discarded producer must not have marked that destination
  // written: the live replacement still needs to publish its own value.
  const Event replacement =
      ValueEvent(e.rob_index, e.rob_gen + 1, e.uop_index, tag, gen,
                 0x1122334455667788ull, true);
  h->Offer(1, replacement);
  h->Drain();
  const typename Harness<Top>::PrfRead fresh = h->PrfProbe(tag, gen);
  Require(fresh.valid && !fresh.mismatch && fresh.data == replacement.value,
          "rob-dead-identity",
          "a discarded completion prevented the recycled destination's live value");
  const typename Harness<Top>::StashRead stored = h->StashProbe(replacement.rob_index);
  Require(stored.valid && stored.value == replacement.value, "rob-dead-identity",
          "the recycled ROB owner did not retain its own retire value");

  std::printf("  [rob-dead] rob_stale=%llu writes=%llu\n",
              static_cast<unsigned long long>(h->Totals().rob_stale - before.rob_stale),
              static_cast<unsigned long long>(h->Totals().written - before.written));
}

// ------------------------------------------- corroboration: no destination
template <typename Top>
void PhaseNoDestination(Harness<Top>* h) {
  h->Phase("no-destination-completion");
  Require(h->used_ports() >= 3, "no-destination",
          "the no-destination phase offers on the shared producer slot 2");
  h->Fresh();

  const Tally before = h->Totals();

  // A store: it owes the ROB a completion but carries no register value. The
  // rename port must never be offered it, and no wakeup may be published.
  Event e;
  e.rob_index = 9;
  e.rob_gen = 2;
  e.uop_index = 0;
  e.tag = 0;
  e.gen = 0;
  e.x0 = false;
  e.value_valid = false;
  e.value = 0;
  e.is_store = true;
  h->Offer(2, e);  // the shared MUL/DIV producer is unused otherwise
  h->Drain();

  Require(h->Totals().published - before.published == 1, "no-destination",
          "a store completion was not published to the ROB");
  Require(h->Totals().stores - before.stores == 1, "no-destination",
          "o_store_ctr did not advance");
  Require(h->Totals().written - before.written == 0, "no-destination",
          "a completion with no destination wrote the register file");
  Require(h->Totals().wakeups - before.wakeups == 0, "no-destination",
          "a completion with no destination published a wakeup");
}

// ------------------------------------------------------- ready-table query
template <typename Top>
void PhaseReadyTable(Harness<Top>* h) {
  h->Phase("ready-table");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t tag = 60, gen = 4;
  h->Rename().Assign(tag, gen);
  const Event e = ValueEvent(0, 0, 0, tag, gen, 0x123456789abcdef0ull, true);
  h->Offer(0, e);
  h->Drain();

  Require(h->Totals().written - before.written == 1, "ready-table",
          "the write did not happen");

  // Slot 0 asks the written (tag, generation), slot 1 the same tag at the next
  // generation -- which the tag has never held a value for.
  const uint32_t written_a = h->QProbe(tag, gen, true, tag, gen + 1, true);
  Require((written_a & 1u) != 0, "ready-table",
          "q_written is 0 for the written (tag, generation)");
  Require((written_a & 2u) == 0, "ready-table",
          "q_written is 1 for the same tag at a different generation");

  // Slot 0 asks an unwritten tag, slot 1 is not offered at all.
  const uint32_t written_b = h->QProbe(63, gen, true, tag, gen, false);
  Require((written_b & 1u) == 0, "ready-table", "q_written is 1 for an unwritten tag");
  Require((written_b & 2u) == 0, "ready-table",
          "q_written is 1 for a query slot that was not valid");

  std::printf("  [ready-table] q_written=%u%u / %u%u\n", (written_a >> 1) & 1,
              written_a & 1, (written_b >> 1) & 1, written_b & 1);
}

// ------------------------------------------------ 5. sustained contention
//
// The single same-bank pair above is the smallest instance of the rule. This
// phase runs 48 completions through every producer port this instance owns,
// offering on every port the arbiter will take, so the pending set is full for
// dozens of cycles and same-bank pairs are constant rather than arranged once.
// Two of the 48 carry no destination, so "done without a value" is exercised
// inside traffic rather than in isolation. Nothing may be lost: every completion
// taken is published, every register-writing completion is durable at its own
// generation, and the collision counter must show that the delay really
// happened.
template <typename Top>
void PhaseSustained(Harness<Top>* h) {
  h->Phase("sustained-contention");
  h->Fresh();

  const Tally before = h->Totals();
  const uint64_t coll_before = h->Totals().collisions;
  const uint32_t used = h->used_ports();

  const uint32_t kCount = 48;
  const uint32_t kStore0 = 10, kStore1 = 25;

  // The tag order matters: the arbiter holds at most `used` completions, so two
  // completions are pending together only if they are close in this order. Each
  // group of eight interleaves two members of each bank ((j, j+4) have the same
  // bank), which makes same-bank contention the common case rather than a
  // rarity.
  std::vector<uint32_t> order;
  for (uint32_t base = 0; base + 7 < kCount; base += 8) {
    for (uint32_t j = 0; j < 4; j++) {
      order.push_back(base + j);
      order.push_back(base + j + 4);
    }
  }
  Require(order.size() == kCount, "sustained-contention",
          "the tag order does not span the phase");

  std::deque<Event> work;
  uint64_t expect_writes = 0;
  for (uint32_t i = 0; i < kCount; i++) {
    const uint32_t tag = order[i];
    Event e;
    if (i == kStore0 || i == kStore1) {
      // A completion with no destination: it still owes the ROB an answer.
      e.rob_index = i;
      e.rob_gen = 0;
      e.uop_index = 1;
      e.is_store = true;
    } else {
      const uint32_t gen = 1 + (i % 3);
      h->Rename().Assign(tag, gen);
      e = ValueEvent(/*index=*/i, /*rob_gen=*/0, /*uop=*/0, tag, gen,
                     /*value=*/0x5a5a000000000000ull + i, /*is_load=*/true);
      expect_writes++;
    }
    work.push_back(e);
  }

  uint64_t max_held = 0;
  while (!work.empty()) {
    for (uint32_t port = 0; port < used && !work.empty(); port++) {
      if (!h->Holding(static_cast<int>(port))) {
        h->Offer(static_cast<int>(port), work.front());
        work.pop_front();
      }
    }
    uint64_t held_now = 0;
    for (uint32_t port = 0; port < used; port++) {
      if (h->Holding(static_cast<int>(port))) held_now++;
    }
    if (held_now > max_held) max_held = held_now;
    h->Cycle(/*rst=*/false);
  }
  h->Drain();

  const Tally after = h->Totals();
  Require(after.offered - before.offered == kCount, "sustained-contention",
          "not every offered completion was taken: " +
              std::to_string(after.offered - before.offered) + " of " +
              std::to_string(kCount));
  Require(after.published - before.published == kCount, "sustained-contention",
          "offered != published under sustained contention: " +
              std::to_string(after.published - before.published) + " of " +
              std::to_string(kCount));
  Require(after.written - before.written == expect_writes, "sustained-contention",
          "writes " + std::to_string(after.written - before.written) +
              ", expected " + std::to_string(expect_writes));
  Require(after.wakeups - before.wakeups == expect_writes, "sustained-contention",
          "wakeups " + std::to_string(after.wakeups - before.wakeups) +
              ", expected " + std::to_string(expect_writes));
  Require(after.stale == before.stale && after.duplicate == before.duplicate &&
              after.refused_dst == before.refused_dst,
          "sustained-contention",
          "a live distinct producer was refused: stale=" +
              std::to_string(after.stale - before.stale) + " duplicate=" +
              std::to_string(after.duplicate - before.duplicate) + " refused=" +
              std::to_string(after.refused_dst - before.refused_dst));
  Require(after.stores - before.stores == 2, "sustained-contention",
          "the two no-destination completions were not both published");
  Require(max_held == used, "sustained-contention",
          "the phase never held every producer in one cycle: max " +
              std::to_string(max_held) + " of " + std::to_string(used));
  Require(after.collisions - coll_before > 0, "sustained-contention",
          "the interleaved same-bank tags produced no collision");

  for (uint32_t i = 0; i < kCount; i++) {
    if (i == kStore0 || i == kStore1) continue;
    const uint32_t tag = order[i];
    const uint32_t gen = 1 + (i % 3);
    const uint64_t value = 0x5a5a000000000000ull + i;
    const typename Harness<Top>::PrfRead r = h->PrfProbe(tag, gen);
    Require(r.valid && !r.never_written && !r.mismatch && r.data == value,
            "sustained-contention",
            "tag " + std::to_string(tag) + " gen " + std::to_string(gen) +
                " is not durable: holds " + mosaic::Hex(r.data));
  }

  std::printf("  [sustained] offered=%llu published=%llu writes=%llu "
              "wakeups=%llu collisions=%llu max-held=%llu\n",
              static_cast<unsigned long long>(after.offered - before.offered),
              static_cast<unsigned long long>(after.published - before.published),
              static_cast<unsigned long long>(after.written - before.written),
              static_cast<unsigned long long>(after.wakeups - before.wakeups),
              static_cast<unsigned long long>(after.collisions - coll_before),
              static_cast<unsigned long long>(max_held));
}

// ---------------------------------------------------- 6. generation wrap
//
// The generation the arbiter hands rename and the wakeup is 7 bits, so the
// allocation counter wraps. This phase sweeps the whole space 0..127 on one tag,
// writing and reading back at each generation, then wraps 127 -> 0 and writes
// again. The ready table, which keeps one (written, generation) pair per tag,
// must name the generation just written and no earlier one -- so it is asked
// after every write, once for the current generation and once for the previous
// one.
//
// The wire generation is 8 bits, so a completion whose destination generation
// has bit 7 set is also offered: the low 7 bits go to rename and the wakeup and
// the 8th bit is counted (`o_wide_gen_ctr`) rather than silently dropped.
template <typename Top>
void PhaseGenerationWrap(Harness<Top>* h) {
  h->Phase("generation-wrap");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t tag = 33;  // bank 1
  const uint32_t kSteps = 128;

  for (uint32_t gen = 0; gen < kSteps; gen++) {
    h->Rename().Assign(tag, gen);
    const uint64_t value = 0x7700000000000000ull + gen;
    const Event e = ValueEvent(/*index=*/gen % 64, /*rob_gen=*/gen / 64,
                               /*uop=*/0, tag, gen, value, /*is_load=*/true);
    h->Offer(0, e);
    h->Drain();

    Require(h->Totals().written - before.written == gen + 1, "generation-wrap",
            "generation " + std::to_string(gen) + " did not write");
    const typename Harness<Top>::PrfRead r = h->PrfProbe(tag, gen);
    Require(r.valid && !r.never_written && !r.mismatch && r.data == value,
            "generation-wrap",
            "generation " + std::to_string(gen) + " is not durable: holds " +
                mosaic::Hex(r.data));
    Require((h->QProbe(tag, gen, true, 0, 0, false) & 1u) != 0, "generation-wrap",
            "the ready table does not name the written generation " +
                std::to_string(gen));
    const uint32_t prev = (gen + kSteps - 1) % kSteps;
    Require((h->QProbe(tag, prev, true, 0, 0, false) & 1u) == 0, "generation-wrap",
            "the ready table still names the previous generation " +
                std::to_string(prev));
  }

  // 127 -> 0: the numeric generation is recycled. The write must land and the
  // ready table must follow the write that just happened.
  h->Rename().Assign(tag, 0);
  const uint64_t wrap_value = 0x9900000000000000ull;
  const Event w = ValueEvent(/*index=*/0, /*rob_gen=*/2, /*uop=*/0, tag, 0,
                             wrap_value, /*is_load=*/true);
  h->Offer(0, w);
  h->Drain();
  Require(h->Totals().written - before.written == kSteps + 1, "generation-wrap",
          "the wrap-around write did not land");
  const typename Harness<Top>::PrfRead wr = h->PrfProbe(tag, 0);
  Require(wr.valid && !wr.mismatch && wr.data == wrap_value, "generation-wrap",
          "the wrapped generation is not durable: holds " + mosaic::Hex(wr.data));
  Require((h->QProbe(tag, 0, true, 0, 0, false) & 1u) != 0, "generation-wrap",
          "the ready table does not name the wrapped generation");
  Require((h->QProbe(tag, 127, true, 0, 0, false) & 1u) == 0, "generation-wrap",
          "the ready table still names the pre-wrap generation 127");

  // The 8-bit wire generation: bit 7 set, low 7 bits 8.
  const uint32_t wide = 0x88u;
  h->Rename().Assign(tag, wide & 0x7fu);
  const uint64_t wide_value = 0xabc0000000000000ull;
  const Event we = ValueEvent(/*index=*/1, /*rob_gen=*/2, /*uop=*/0, tag, wide,
                              wide_value, /*is_load=*/true);
  h->Offer(0, we);
  h->Drain();
  Require(h->Totals().wide_gen - before.wide_gen == 1, "generation-wrap",
          "o_wide_gen_ctr did not count the 8-bit generation");
  Require(h->Totals().written - before.written == kSteps + 2, "generation-wrap",
          "the 8-bit-generation write did not land");
  const typename Harness<Top>::PrfRead we_r = h->PrfProbe(tag, wide);
  Require(we_r.valid && !we_r.mismatch && we_r.data == wide_value,
          "generation-wrap",
          "the 8-bit generation is not durable: holds " + mosaic::Hex(we_r.data));
  Require((h->QProbe(tag, wide & 0x7fu, true, 0, 0, false) & 1u) != 0,
          "generation-wrap",
          "the ready table does not name the low 7 bits of the 8-bit generation");

  std::printf("  [generation-wrap] swept=%u writes=%llu wide=%llu\n", kSteps,
              static_cast<unsigned long long>(h->Totals().written - before.written),
              static_cast<unsigned long long>(h->Totals().wide_gen - before.wide_gen));
}

// ------------------------------------------------------ 7. every bank busy
//
// The register file has one write port per bank but the arbitration above is
// single-writer: exactly one bank takes a write per cycle, and it is the home
// bank of the selected destination. This phase offers one completion per
// producer in one cycle, whose home banks walk all four across two bursts, so
// the per-cycle comparison sees the bank decode for each of them. A phase that
// covered only one bank would not notice a destination routed to the wrong
// bank.
template <typename Top>
void PhaseAllBanks(Harness<Top>* h) {
  h->Phase("all-banks-busy");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t used = h->used_ports();

  // Keep the physical destinations disjoint between bursts while shifting
  // their banks by one. Generation changes do not preserve an older value in
  // a reused physical tag, so aliasing two bursts would invalidate readback.
  const uint32_t burst_stride = ((used + 3u) / 4u) * 4u + 1u;
  auto burst_tag = [burst_stride](uint32_t source, uint32_t burst) {
    return source + burst_stride * burst;
  };
  auto burst_value = [](uint32_t source, uint32_t burst) {
    return 0x1111000000000000ull + 16ull * burst + source + 1;
  };

  uint32_t idx = 0;
  std::vector<Event> offered;
  offered.reserve(2u * used);
  for (uint32_t b = 0; b < 2; b++) {
    for (uint32_t p = 0; p < used; p++) {
      const uint32_t tag = burst_tag(p, b);
      const uint32_t gen = 1 + idx;
      h->Rename().Assign(tag, gen);
      const Event e = ValueEvent(idx, 0, 0, tag, gen, burst_value(p, b),
                                 /*is_load=*/true);
      h->Offer(static_cast<int>(p), e);
      offered.push_back(e);
      idx++;
    }
    h->Cycle(/*rst=*/false);
    Require(h->Totals().offered - before.offered == used * (b + 1), "all-banks-busy",
            "a burst of one completion per producer was not taken into all "
            "holding slots");
    h->Drain();
  }

  Require(h->Totals().written - before.written == 2u * used, "all-banks-busy",
          "not every burst write landed: " +
              std::to_string(h->Totals().written - before.written));
  for (uint32_t bank = 0; bank < 4; bank++) {
    Require(h->BankSeen(bank), "all-banks-busy",
            "bank " + std::to_string(bank) + " never took a write");
  }
  for (const Event& e : offered) {
    const typename Harness<Top>::PrfRead r = h->PrfProbe(e.tag, e.gen);
    Require(r.valid && !r.mismatch && r.data == e.value, "all-banks-busy",
            "tag " + std::to_string(e.tag) + " (bank " +
                std::to_string(e.tag % 4) + ") is not durable: holds " +
                mosaic::Hex(r.data));
  }

  std::printf("  [all-banks] writes=%llu banks=0,1,2,3\n",
              static_cast<unsigned long long>(h->Totals().written - before.written));
}

// ------------------------------------------- 8. the consumer reads it back
//
// The claim "the value is visible when the wakeup says it is ready" has been
// argued combinationally until now: the per-cycle check proves the write port
// presents the value in the same cycle as the wakeup, but nothing *observed* a
// consumer use it afterwards. This phase steps to the cycle the wakeup is
// presented on, and on the very next cycle -- the earliest a consumer could
// latch the value -- reads the (tag, generation) back out of the elaborated
// register file and requires the woken value, with no generation mismatch. The
// retire stash is read in the same breath.
template <typename Top>
void PhasePostWakeupRead(Harness<Top>* h) {
  h->Phase("post-wakeup-read");
  h->Fresh();

  const Tally before = h->Totals();
  const uint32_t tag = 50;  // bank 2
  const uint32_t gen = 2;
  h->Rename().Assign(tag, gen);
  const uint64_t value = 0xfeedfacecafebeefull;
  const Event e = ValueEvent(/*index=*/0, /*rob_gen=*/0, /*uop=*/0, tag, gen,
                             value, /*is_load=*/true);
  h->Offer(0, e);

  bool seen = false;
  for (int i = 0; i < 8 && !seen; i++) {
    h->Cycle(/*rst=*/false);
    if (h->LastWakeup().valid) seen = true;
  }
  Require(seen, "post-wakeup-read", "no value-visible wakeup was published");
  Require(h->LastWakeup().tag == tag && h->LastWakeup().gen == gen &&
              h->LastWakeup().value == value,
          "post-wakeup-read",
          "the wakeup does not name the value that was written: tag=" +
              std::to_string(h->LastWakeup().tag) + " gen=" +
              std::to_string(h->LastWakeup().gen) + " val=" +
              mosaic::Hex(h->LastWakeup().value));

  // The edge of the wakeup cycle has been applied: this read is the cycle after
  // the wakeup, through real storage, with the matching generation.
  const typename Harness<Top>::PrfRead r = h->PrfProbe(tag, gen);
  Require(r.valid && !r.never_written, "post-wakeup-read",
          "the register file has no value on the cycle after the wakeup");
  Require(!r.mismatch, "post-wakeup-read",
          "the register file reports a generation mismatch on the cycle after "
          "the wakeup");
  Require(r.data == value, "post-wakeup-read",
          "the register file holds " + mosaic::Hex(r.data) +
              " on the cycle after the wakeup, expected " + mosaic::Hex(value));

  const typename Harness<Top>::StashRead s = h->StashProbe(0);
  Require(s.valid && s.value == value, "post-wakeup-read",
          "the retire stash does not hold the value after the wakeup: holds " +
              mosaic::Hex(s.value));

  Require(h->Totals().wakeups - before.wakeups == 1, "post-wakeup-read",
          "expected exactly one wakeup in this phase");

  std::printf("  [post-wakeup-read] value=%s visible-on-next-cycle\n",
              mosaic::Hex(value).c_str());
}

// The conservation identity over one harness's whole run. The arbiter holds a
// completion it has taken rather than dropping it, so the count of completions
// taken from the producers and the count of publications must agree. And every
// publication is exactly one of: a durable write, a stale refusal, a duplicate
// refusal, a refusal for a destination that could not be written, or a
// completion that carried no destination -- nothing else may consume a
// publication.
inline void CheckConservation(const Tally& t) {
  Require(t.published == t.offered, "conservation",
          "offered " + std::to_string(t.offered) + " != published " +
              std::to_string(t.published));
  Require(t.wakeups == t.written, "conservation",
          "every durable write must publish exactly one wakeup: writes " +
              std::to_string(t.written) + ", wakeups " + std::to_string(t.wakeups));
  Require(t.published == t.written + t.stale + t.duplicate + t.refused_dst + t.nodst,
          "conservation",
          "published " + std::to_string(t.published) + " != written " +
              std::to_string(t.written) + " + stale " + std::to_string(t.stale) +
              " + duplicate " + std::to_string(t.duplicate) + " + refused " +
              std::to_string(t.refused_dst) + " + no-destination " +
              std::to_string(t.nodst));
}

}  // namespace wb

#endif  // MOSAIC_WB_ENV_H_
