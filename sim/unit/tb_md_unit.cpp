// CASE=muldiv.engine_arbitration: real per-core MUL/DIV resource ownership.
// Expected arithmetic is independent of DUT counters. A 32-bit younger MUL
// must overtake an older 64-bit DIV only when another real engine is available.
#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

#include "Vmosaic_md_unit_tb.h"
#include "mosaic_platform.h"
#include "sim_common.h"

namespace {
constexpr uint8_t kMul = 0;
constexpr uint8_t kMulH = 1;
constexpr uint8_t kMulHSU = 2;
constexpr uint8_t kMulHU = 3;
constexpr uint8_t kDiv = 4;
constexpr uint8_t kDivU = 5;
constexpr uint8_t kRem = 6;
constexpr uint8_t kRemU = 7;
constexpr unsigned kWaitCycles = 96;
constexpr unsigned kHoldCycles = 80;

struct Failure { std::string what; };

struct Identity {
  uint32_t hart = 0;
  uint32_t rob = 0;
  uint32_t rob_gen = 0;
  uint32_t uop = 0;
  uint32_t tag = 0;
  uint32_t tag_gen = 0;

  bool operator==(const Identity& rhs) const {
    return hart == rhs.hart && rob == rhs.rob && rob_gen == rhs.rob_gen &&
           uop == rhs.uop && tag == rhs.tag && tag_gen == rhs.tag_gen;
  }
};

struct Request {
  uint8_t op = kMul;
  bool word = false;
  uint64_t a = 0;
  uint64_t b = 0;
  Identity id;
  uint64_t value = 0;
};

struct Observation {
  uint64_t cycle = 0;
  bool ready = false;
  bool valid = false;
  bool busy = false;
  Identity id;
  uint64_t value = 0;
  bool x0 = false;
  bool value_valid = false;
  bool exception = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
  bool is_store = false;
  bool is_load = false;

  bool SameResult(const Observation& rhs) const {
    return valid == rhs.valid && id == rhs.id && value == rhs.value &&
           x0 == rhs.x0 && value_valid == rhs.value_valid &&
           exception == rhs.exception && cause == rhs.cause && tval == rhs.tval &&
           is_store == rhs.is_store && is_load == rhs.is_load;
  }
};

uint32_t Mask(uint32_t width) {
  if (width == 0 || width > 32) throw Failure{"unusable generated identity width"};
  return width == 32 ? UINT32_MAX : (uint32_t{1} << width) - 1;
}

class Harness {
 public:
  Harness(Vmosaic_md_unit_tb* dut, mosaic::Reporter* reporter, uint64_t max_cycles)
      : dut_(dut), reporter_(reporter), max_cycles_(max_cycles) {}

  void Check(bool ok, const std::string& name) {
    reporter_->Check(ok, name);
    if (!ok) throw Failure{name};
  }

  void Reset() {
    for (unsigned i = 0; i < 4; ++i) Cycle(nullptr, false, false, true);
  }

  void Configure() {
    engines_ = MOSAIC_CFG_MULDIV_UNITS;
    hart_ = dut_->o_hart;
    rob_entries_ = MOSAIC_CFG_ROB_ENTRIES;
    rob_gen_mask_ = Mask(dut_->o_rob_gen_w);
    uop_mask_ = Mask(dut_->o_uop_index_w);
    tag_mask_ = Mask(dut_->o_dst_tag_w);
    tag_gen_mask_ = Mask(dut_->o_dst_gen_w);
    if (engines_ == 0 || engines_ > 4 || engines_ > rob_entries_ || tag_mask_ < 4) {
      throw Failure{"MD arbitration case requires 1..4 engines within ROB capacity and usable PRF identities"};
    }
    if (rob_entries_ - 1 > Mask(dut_->o_rob_index_w)) {
      throw Failure{"generated ROB index cannot represent its capacity"};
    }
  }

  unsigned engines() const { return engines_; }

  Request Op(uint32_t token, uint8_t op, bool word, uint64_t a, uint64_t b,
             uint64_t value) const {
    Request r;
    r.op = op;
    r.word = word;
    r.a = a;
    r.b = b;
    const uint32_t tag_span = tag_mask_ < 7 ? tag_mask_ : 7;
    r.id = Identity{hart_, token % rob_entries_, token & rob_gen_mask_,
                    token & uop_mask_, 1 + token % tag_span, token & tag_gen_mask_};
    r.value = value;
    return r;
  }

  Request NewGeneration(const Request& old, uint8_t op, bool word,
                        uint64_t a, uint64_t b, uint64_t value) const {
    Request r = old;
    r.op = op;
    r.word = word;
    r.a = a;
    r.b = b;
    r.value = value;
    r.id.rob_gen ^= 1u;
    r.id.tag_gen ^= 1u;
    r.id.uop = (r.id.uop + 1u) & uop_mask_;
    return r;
  }

  Observation Cycle(const Request* request = nullptr, bool ready = false,
                    bool flush = false, bool reset = false) {
    if (cycles_ >= max_cycles_) throw Failure{"MD arbitration exceeded max-cycles"};
    const Request idle;
    const Request& r = request ? *request : idle;
    dut_->clk = 0;
    dut_->rst = reset;
    dut_->req_valid = request != nullptr;
    dut_->req_op = r.op;
    dut_->req_w = r.word;
    dut_->req_a = r.a;
    dut_->req_b = r.b;
    dut_->req_rob_index = r.id.rob;
    dut_->req_rob_gen = r.id.rob_gen;
    dut_->req_uop_index = r.id.uop;
    dut_->req_dst_tag = r.id.tag;
    dut_->req_dst_gen = r.id.tag_gen;
    dut_->flush = flush;
    dut_->wb_ready = ready;
    dut_->eval();

    Observation o;
    o.cycle = cycles_;
    o.ready = dut_->req_ready != 0;
    o.valid = dut_->wb_valid != 0;
    o.busy = dut_->o_busy != 0;
    o.id = Identity{dut_->wb_hart, dut_->wb_rob_index, dut_->wb_rob_gen,
                    dut_->wb_uop_index, dut_->wb_dst_tag, dut_->wb_dst_gen};
    o.value = dut_->wb_value;
    o.x0 = dut_->wb_dst_x0 != 0;
    o.value_valid = dut_->wb_value_valid != 0;
    o.exception = dut_->wb_exc_valid != 0;
    o.cause = dut_->wb_exc_cause;
    o.tval = dut_->wb_exc_tval;
    o.is_store = dut_->wb_is_store != 0;
    o.is_load = dut_->wb_is_load != 0;

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;
    return o;
  }

  Observation WaitResult() {
    for (unsigned i = 0; i < kWaitCycles; ++i) {
      const Observation o = Cycle();
      if (o.valid) return o;
    }
    throw Failure{"completion: every accepted MD operation reaches writeback"};
  }

  void Result(const Observation& o, const Request& r, const std::string& name) {
    Check(o.valid && o.id == r.id,
          name + ": completion preserves hart, ROB/uop and PRF generations");
    Check(o.value == r.value, name + ": signedness, word extension and result belong to that operation");
    Check(o.x0 == (r.id.tag == 0) && o.value_valid == (r.id.tag != 0) &&
              !o.exception && o.cause == 0 && o.tval == 0 && !o.is_store && !o.is_load,
          name + ": ordinary completion answers the ROB and writes only a real destination");
  }

  void Hold(const Observation& first, unsigned cycles, const std::string& name) {
    bool stable = true;
    for (unsigned i = 0; i < cycles; ++i) {
      stable = Cycle().SameResult(first) && stable;
    }
    Check(stable, name + ": stalled WB keeps all identity, value and event fields stable");
  }

  void Consume(const Request& r, const std::string& name) {
    Result(Cycle(nullptr, true), r, name);
  }

  void Quiet(const std::string& name) {
    bool quiet = true;
    for (unsigned i = 0; i < kWaitCycles; ++i) {
      const Observation o = Cycle(nullptr, true);
      quiet = !o.valid && !o.busy && quiet;
    }
    Check(quiet, name + ": no duplicate or stale completion and all engines are idle");
  }

  void Counts(uint32_t accepted, uint32_t completed, uint32_t cancelled,
              uint32_t killed, const std::string& name) {
    Check(dut_->o_accepted_ctr == accepted && dut_->o_completed_ctr == completed &&
              dut_->o_cancelled_ctr == cancelled && dut_->o_killed_res_ctr == killed,
          name + ": aggregate counters count actual admission, consumption and flush events");
  }

 private:
  Vmosaic_md_unit_tb* dut_;
  mosaic::Reporter* reporter_;
  uint64_t max_cycles_;
  uint64_t cycles_ = 0;
  unsigned engines_ = 0;
  uint32_t hart_ = 0;
  uint32_t rob_entries_ = 0;
  uint32_t rob_gen_mask_ = 0;
  uint32_t uop_mask_ = 0;
  uint32_t tag_mask_ = 0;
  uint32_t tag_gen_mask_ = 0;
};

void Overlap(Harness* h) {
  h->Reset();
  const Request older = h->Op(0, kDiv, false, 0xffffffffffffff9cull, 7,
                              0xfffffffffffffff2ull);  // -100 / 7 = -14
  // Upper halves are deliberately non-sign-extensions; MULW uses only low 32.
  const Request younger = h->Op(1, kMul, true, 0x12345678fffffffdull,
                                0x8765432100000007ull, 0xffffffffffffffebull);
  const Observation start = h->Cycle(&older);
  h->Check(start.ready, "overlap: older 64-bit division is accepted");
  const Observation admission = h->Cycle(&younger);
  if (h->engines() > 1) {
    h->Check(admission.ready && !admission.valid && admission.busy,
             "overlap: a second independent operation is accepted while division executes");
    const Observation fast = h->WaitResult();
    h->Result(fast, younger, "out-of-order word multiply");
    h->Check(fast.cycle - admission.cycle == 33,
             "word latency: overlap preserves the leaf's 32-iteration contract");
    // Engine 0 completes after engine 1 has locked the stalled WB offer.
    h->Hold(fast, kHoldCycles, "overlap arbitration lock");
    h->Consume(younger, "younger multiply consumed once");
    h->Result(h->WaitResult(), older, "older division after younger multiply");
    h->Consume(older, "older division consumed once");
  } else {
    h->Check(!admission.ready && !admission.valid && admission.busy,
             "singleton: a busy engine refuses the younger operation");
    const Observation slow = h->WaitResult();
    h->Result(slow, older, "singleton division");
    h->Check(slow.cycle - start.cycle == 65,
             "full-width latency: singleton preserves the leaf's 64-iteration contract");
    h->Hold(slow, 5, "singleton backpressure");
    h->Consume(older, "singleton division consumed once");
    const Observation retry = h->Cycle(&younger);
    h->Check(retry.ready, "singleton: refused request can issue after WB");
    const Observation word = h->WaitResult();
    h->Result(word, younger, "singleton word multiply");
    h->Check(word.cycle - retry.cycle == 33, "word latency: singleton preserves the leaf contract");
    h->Consume(younger, "singleton multiply consumed once");
  }
  h->Quiet("overlap drain");
  h->Counts(2, 2, 0, 0, "overlap accounting");
}

void CapacityAndReuse(Harness* h) {
  h->Reset();
  std::vector<Request> operations;
  operations.reserve(h->engines());
  const uint8_t ops[] = {kRem, kDivU, kMulH, kMulHSU};
  const uint64_t a[] = {0xffffffffffffff9cull, 0xfedcba9876543210ull,
                        0xfffffffffffffffeull, 0xfffffffffffffffeull};
  const uint64_t b[] = {7, 16, 3, 0xffffffffffffffffull};
  const uint64_t values[] = {0xfffffffffffffffeull, 0x0fedcba987654321ull,
                             0xffffffffffffffffull, 0xfffffffffffffffeull};
  for (unsigned i = 0; i < h->engines(); ++i) {
    operations.push_back(h->Op(i, ops[i], false, a[i], b[i], values[i]));
    h->Check(h->Cycle(&operations.back()).ready,
             "capacity: every configured engine accepts before any full-width result completes");
  }
  Request extra = h->NewGeneration(operations[0], kDivU, true,
                                    0x12345678ffffffffull, 0x8765432100000002ull,
                                    0x000000007fffffffull);
  extra.id.tag = 0;  // rd=x0 still owes its ROB generation a completion.
  h->Check(!h->Cycle(&extra).ready, "capacity: a full pool refuses rather than loses a request");
  const Observation first = h->WaitResult();
  h->Hold(first, kHoldCycles, "capacity held result while all engines finish");
  h->Check(!h->Cycle(&extra).ready, "capacity: completed but unconsumed engines remain occupied");

  std::vector<bool> seen(operations.size(), false);
  auto record = [&](const Observation& o) {
    for (size_t i = 0; i < operations.size(); ++i) {
      if (o.id == operations[i].id) {
        h->Check(!seen[i], "capacity: each occupied engine publishes exactly once");
        h->Result(o, operations[i], "capacity engine " + std::to_string(i));
        seen[i] = true;
        return;
      }
    }
    h->Check(false, "capacity: WB must belong to an accepted identity");
  };
  record(h->Cycle(nullptr, true));
  const Observation reuse = h->Cycle(&extra, h->engines() > 1);
  h->Check(reuse.ready, "reuse: a consumed engine admits a new ROB generation");
  if (h->engines() > 1) {
    h->Check(reuse.valid && !(reuse.id == extra.id),
             "simultaneous: a free engine accepts while another engine's WB is consumed");
    record(reuse);
  } else {
    h->Check(!reuse.valid, "singleton reuse: no duplicate WB accompanies admission");
  }
  const unsigned remaining = h->engines() > 1 ? h->engines() - 1 : 1;
  bool extra_seen = false;
  for (unsigned i = 0; i < remaining; ++i) {
    const Observation o = h->WaitResult();
    if (o.id == extra.id) {
      h->Check(!extra_seen, "reuse: destination-less operation publishes once");
      h->Result(o, extra, "reused engine x0 word division");
      extra_seen = true;
    } else {
      record(o);
    }
    h->Check(h->Cycle(nullptr, true).SameResult(o), "reuse: WB consumes the selected result");
  }
  bool all_seen = extra_seen;
  for (bool value : seen) all_seen = all_seen && value;
  h->Check(all_seen, "fair arbitration: every waiting result survives engine reuse");
  h->Quiet("capacity drain");
  h->Counts(h->engines() + 1, h->engines() + 1, 0, 0, "capacity accounting");
}

void FlushAndRecovery(Harness* h) {
  h->Reset();
  std::vector<Request> executing;
  executing.reserve(h->engines());
  for (unsigned i = 0; i < h->engines(); ++i) {
    const bool word = i == 1;
    executing.push_back(h->Op(i, word ? kMul : kDiv, word,
                              word ? 0xabcdef01fffffffdull : 0xffffffffffffff9cull,
                              word ? 7 : 0,
                              word ? 0xffffffffffffffebull : 0xffffffffffffffffull));
    h->Check(h->Cycle(&executing.back()).ready, "flush: every engine owns an accepted operation");
  }
  if (h->engines() > 1) {
    h->Result(h->WaitResult(), executing[1], "flush: held word result beside executing divisions");
  }
  // For N=1 this cancels a still-executing division; for N>1 it also kills the
  // held younger word result, while every full-width engine is still executing.
  const Observation killed = h->Cycle(&executing[0], true, true);
  h->Check(!killed.ready && !killed.valid,
           "flush: cancellation wins over simultaneous request and WB");
  h->Quiet("flush of all executing and held ownership");
  const uint32_t first_killed = h->engines() > 1 ? 1 : 0;
  h->Counts(h->engines(), 0, h->engines(), first_killed, "all-engine flush accounting");

  const Request held_op = h->Op(0, kRemU, true, 0x98765432ffffffffull,
                                0x1234567800000002ull, 1);
  h->Check(h->Cycle(&held_op).ready, "held flush: word remainder is accepted");
  const Observation held = h->WaitResult();
  h->Result(held, held_op, "held word remainder");
  h->Hold(held, 3, "held flush backpressure");
  const Observation held_killed = h->Cycle(&held_op, true, true);
  h->Check(!held_killed.ready && !held_killed.valid,
           "held flush: neither WB nor a replacement request survives cancellation");
  h->Quiet("held flush drain");
  h->Counts(h->engines() + 1, 0, h->engines() + 1, first_killed + 1,
             "held flush accounting");

  // Reuse every cancelled engine/ROB slot with new ROB and PRF generations.
  // The first also reuses the held word operation's destination with a 64-bit
  // unsigned high multiply, so stale word handling or identity cannot match.
  std::vector<Request> recovery;
  recovery.reserve(h->engines());
  for (unsigned i = 0; i < h->engines(); ++i) {
    const Request& old = i == 0 ? held_op : executing[i];
    recovery.push_back(h->NewGeneration(old, kMulHU, false,
                                        0xffffffffffffffffull, i + 2, i + 1));
    h->Check(h->Cycle(&recovery.back()).ready, "recovery: flushed pool accepts new generations");
  }
  std::vector<bool> seen(recovery.size(), false);
  for (unsigned n = 0; n < h->engines(); ++n) {
    const Observation o = h->WaitResult();
    bool found = false;
    for (unsigned i = 0; i < recovery.size(); ++i) {
      if (o.id == recovery[i].id) {
        h->Check(!seen[i], "recovery: a new generation completes once");
        h->Result(o, recovery[i], "post-flush unsigned high multiply");
        seen[i] = true;
        found = true;
        break;
      }
    }
    h->Check(found, "recovery: only a post-flush identity may complete");
    h->Check(h->Cycle(nullptr, true).SameResult(o), "recovery: consume matching new generation");
  }
  h->Quiet("generation recovery drain");
  h->Counts(2 * h->engines() + 1, h->engines(), h->engines() + 1,
             first_killed + 1, "generation recovery accounting");
}

void ArithmeticAndLatency(Harness* h) {
  h->Reset();
  // Exact RISC-V results, with both zero and nonzero operands. The widths alone
  // determine latency; changing data or signedness must not add an early-out.
  const Request cases[] = {
      h->Op(0, kMul, false, 0, 0xffffffffffffffffull, 0),
      h->Op(1, kMul, false, 0xfffffffffffffffdull, 7, 0xffffffffffffffebull),
      h->Op(2, kDiv, false, 0, 7, 0),
      h->Op(3, kDiv, false, 0xffffffffffffff9cull, 0, 0xffffffffffffffffull),
      h->Op(4, kDiv, true, 0x1234567880000000ull, 0x87654321ffffffffull, 0xffffffff80000000ull),
      h->Op(5, kDivU, true, 0x1234567880000000ull, 0x8765432100000001ull, 0xffffffff80000000ull),
      h->Op(6, kRem, true, 0x12345678ffffffefull, 0x8765432100000005ull, 0xfffffffffffffffeull),
      h->Op(7, kMul, true, 0x1234567800000000ull, 0x8765432187654321ull, 0),
  };
  for (const Request& r : cases) {
    const Observation start = h->Cycle(&r);
    h->Check(start.ready, "arithmetic: idle engine accepts the next operation");
    const Observation result = h->WaitResult();
    h->Result(result, r, "arithmetic operation " + std::to_string(r.op));
    h->Check(result.cycle - start.cycle == (r.word ? 33u : 65u),
             "latency: fixed control width, independent of operand values and operation");
    h->Consume(r, "arithmetic result consumed once");
  }
  h->Quiet("arithmetic drain");
  h->Counts(8, 8, 0, 0, "arithmetic accounting");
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
  mosaic::Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_md_unit_tb dut;
  Harness h(&dut, &reporter, options.max_cycles);
  bool completed = false;
  std::string detail;
  try {
    h.Reset();
    h.Configure();
    Overlap(&h);
    CapacityAndReuse(&h);
    FlushAndRecovery(&h);
    ArithmeticAndLatency(&h);
    completed = true;
    detail = "engines=" + std::to_string(h.engines()) +
             " overlap, held WB, capacity/reuse, simultaneous admission/WB, flush, generations, arithmetic";
  } catch (const Failure& failure) {
    reporter.Mismatch(failure.what, "MD engine ownership contract", "contract violated");
    detail = failure.what;
  }
  dut.final();
  return reporter.Finish(completed && reporter.failures() == 0 ? "PASS" : "FAIL", detail);
}
