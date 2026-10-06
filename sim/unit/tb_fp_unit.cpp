// CASE=fp.engine_arbitration: consumer-visible FP resource ownership.
// Exact binary operands/results are derived from IEEE-754 and the RISC-V
// boxing/fflags rules, not from DUT counters. A division has the mosaic_fpu
// contract's 66-cycle latency; a fast independent result must overtake it when
// more than one real engine is configured. A stalled fast result is held until
// after the older division completes, exercising the arbitration lock.
#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

#include "Vmosaic_fp_unit_tb.h"
#include "sim_common.h"

namespace {

constexpr uint8_t kAdd = 0;
constexpr uint8_t kMul = 2;
constexpr uint8_t kDiv = 3;
constexpr uint8_t kLess = 11;
constexpr uint8_t kHalfFromSingle = 21;
constexpr uint32_t kNx = 1;
constexpr uint32_t kOf = 4;
constexpr uint32_t kDz = 8;
constexpr uint32_t kNv = 16;
constexpr unsigned kWaitCycles = 128;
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
  uint8_t op = kAdd;
  bool single = false;
  uint8_t rm = 0;
  uint8_t frm = 0;
  bool dst_fp = true;
  bool src1_fp = true;
  bool src2_fp = true;
  uint64_t a = 0;
  uint64_t b = 0;
  Identity id;
  uint64_t value = 0;
  uint32_t flags = 0;
};

struct Observation {
  bool ready = false;
  bool valid = false;
  bool busy = false;
  Identity id;
  uint64_t value = 0;
  uint32_t flags = 0;
  bool x0 = false;
  bool value_valid = false;
  bool modifies_fs = false;
  bool exception = false;

  bool SameResult(const Observation& rhs) const {
    return valid == rhs.valid && id == rhs.id && value == rhs.value &&
           flags == rhs.flags && x0 == rhs.x0 && value_valid == rhs.value_valid &&
           modifies_fs == rhs.modifies_fs && exception == rhs.exception;
  }
};

uint64_t BoxSingle(uint32_t bits) { return 0xffffffff00000000ull | bits; }

uint32_t Mask(uint32_t width) {
  if (width == 0 || width > 32) throw Failure{"unusable generated identity width"};
  return width == 32 ? UINT32_MAX : (uint32_t{1} << width) - 1;
}

class Harness {
 public:
  Harness(Vmosaic_fp_unit_tb* dut, mosaic::Reporter* reporter, uint64_t max_cycles)
      : dut_(dut), reporter_(reporter), max_cycles_(max_cycles) {}

  void Check(bool ok, const std::string& name) {
    reporter_->Check(ok, name);
    if (!ok) throw Failure{name};
  }

  void Reset() {
    for (unsigned i = 0; i < 4; ++i) Cycle(nullptr, false, false, true);
  }

  void Configure() {
    engines_ = dut_->o_engine_count;
    hart_ = dut_->o_hart;
    rob_mask_ = Mask(dut_->o_rob_index_w);
    rob_gen_mask_ = Mask(dut_->o_rob_gen_w);
    uop_mask_ = Mask(dut_->o_uop_index_w);
    tag_mask_ = Mask(dut_->o_dst_tag_w);
    tag_gen_mask_ = Mask(dut_->o_dst_gen_w);
    if (engines_ == 0 || engines_ > 4 || rob_mask_ < 7 || tag_mask_ < 7) {
      throw Failure{"FP arbitration case requires 1..4 engines and usable ROB/PRF identities"};
    }
  }

  unsigned engines() const { return engines_; }

  Request Op(uint32_t token, uint8_t op, bool single, uint64_t a, uint64_t b,
             uint64_t value, uint32_t flags) const {
    Request r;
    r.op = op;
    r.single = single;
    r.a = a;
    r.b = b;
    const uint32_t tag = (token + 1) & tag_mask_;
    r.id = Identity{hart_, token & rob_mask_, (token >> 1) & rob_gen_mask_,
                    token & uop_mask_, tag == 0 ? 1u : tag,
                    token & tag_gen_mask_};
    r.value = value;
    r.flags = flags;
    return r;
  }

  Observation Cycle(const Request* request = nullptr, bool ready = false,
                    bool flush = false, bool reset = false) {
    if (cycles_ >= max_cycles_) throw Failure{"FP arbitration exceeded max-cycles"};
    const Request idle;
    const Request& r = request ? *request : idle;
    dut_->clk = 0;
    dut_->rst = reset;
    dut_->req_valid = request != nullptr;
    dut_->req_op = r.op;
    dut_->req_fmt = r.single;
    dut_->req_rm = r.rm;
    dut_->req_dst_fp = r.dst_fp;
    dut_->req_src1_fp = r.src1_fp;
    dut_->req_src2_fp = r.src2_fp;
    dut_->req_iw = 0;
    dut_->req_is = 0;
    dut_->req_a = r.a;
    dut_->req_b = r.b;
    // The fp_unit case drives no fused operation, so the third operand is zero.
    dut_->req_c = 0;
    dut_->req_rob_index = r.id.rob;
    dut_->req_rob_gen = r.id.rob_gen;
    dut_->req_uop_index = r.id.uop;
    dut_->req_dst_tag = r.id.tag;
    dut_->req_dst_gen = r.id.tag_gen;
    dut_->frm = r.frm;
    dut_->flush = flush;
    dut_->wb_ready = ready;
    dut_->eval();

    Observation o;
    o.ready = dut_->req_ready != 0;
    o.valid = dut_->wb_valid != 0;
    o.busy = dut_->o_busy != 0;
    o.id = Identity{dut_->wb_hart, dut_->wb_rob_index, dut_->wb_rob_gen,
                    dut_->wb_uop_index, dut_->wb_dst_tag, dut_->wb_dst_gen};
    o.value = dut_->wb_value;
    o.flags = dut_->wb_fflags;
    o.x0 = dut_->wb_dst_x0 != 0;
    o.value_valid = dut_->wb_value_valid != 0;
    o.modifies_fs = dut_->wb_modifies_fs != 0;
    o.exception = dut_->wb_exc_valid != 0;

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
    throw Failure{"completion: every accepted FP operation reaches writeback"};
  }

  void Result(const Observation& o, const Request& r, const std::string& name) {
    Check(o.valid && o.id == r.id,
          name + ": completion preserves hart, ROB/uop and PRF generations");
    Check(o.value == r.value && o.flags == r.flags,
          name + ": value, boxing and fflags belong to that completion");
    Check(o.x0 == (r.id.tag == 0) && o.value_valid == (r.id.tag != 0) &&
              o.modifies_fs && !o.exception,
          name + ": destination-less completion still answers the ROB without a PRF write");
  }

  void Hold(const Observation& first, unsigned cycles, const std::string& name) {
    bool stable = true;
    for (unsigned i = 0; i < cycles; ++i) {
      stable = Cycle().SameResult(first) && stable;
    }
    Check(stable, name + ": stalled WB keeps all identity, value and flag fields stable");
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

 private:
  Vmosaic_fp_unit_tb* dut_;
  mosaic::Reporter* reporter_;
  uint64_t max_cycles_;
  uint64_t cycles_ = 0;
  unsigned engines_ = 0;
  uint32_t hart_ = 0;
  uint32_t rob_mask_ = 0;
  uint32_t rob_gen_mask_ = 0;
  uint32_t uop_mask_ = 0;
  uint32_t tag_mask_ = 0;
  uint32_t tag_gen_mask_ = 0;
};

void Overlap(Harness* h) {
  h->Reset();
  // 1/3 rounds to 0x3fd5555555555555 with NX. Largest finite single * 2
  // rounds to +infinity with OF|NX; its boxed format differs from the division.
  const Request older = h->Op(1, kDiv, false, 0x3ff0000000000000ull,
                              0x4008000000000000ull, 0x3fd5555555555555ull, kNx);
  const Request younger = h->Op(6, kMul, true, BoxSingle(0x7f7fffff),
                                BoxSingle(0x40000000), BoxSingle(0x7f800000), kOf | kNx);
  h->Check(h->Cycle(&older).ready, "overlap: older division is accepted");
  const Observation admission = h->Cycle(&younger);
  if (h->engines() > 1) {
    h->Check(admission.ready && !admission.valid && admission.busy,
             "overlap: a second independent operation is accepted while division executes");
    const Observation fast = h->WaitResult();
    h->Result(fast, younger, "out-of-order fast operation");
    // Engine 0 finishes while engine 1 owns the stalled WB offer. This catches
    // a combinational priority arbiter that replaces the already offered result.
    h->Hold(fast, kHoldCycles, "overlap arbitration lock");
    h->Consume(younger, "fast operation consumed once");
    h->Result(h->WaitResult(), older, "older division after fast operation");
    h->Consume(older, "older division consumed once");
  } else {
    h->Check(!admission.ready && !admission.valid && admission.busy,
             "singleton: a busy engine cannot consume an independent request");
    const Observation slow = h->WaitResult();
    h->Result(slow, older, "singleton division");
    h->Hold(slow, 5, "singleton backpressure");
    h->Consume(older, "singleton division consumed once");
    h->Check(h->Cycle(&younger).ready, "singleton: held request can issue after WB");
    h->Result(h->WaitResult(), younger, "singleton fast operation");
    h->Consume(younger, "singleton fast operation consumed once");
  }
  h->Quiet("overlap drain");
}

void CapacityAndReuse(Harness* h) {
  h->Reset();
  std::vector<Request> operations;
  operations.reserve(h->engines());
  for (unsigned i = 0; i < h->engines(); ++i) {
    // All are long, but formats and exact answers differ: 6/3=2, 9/3=3,
    // 12/3=4, 15/3=5. Each occupied engine must retain its own boxing metadata.
    constexpr uint64_t numerators[] = {0x4018000000000000ull, 0x4022000000000000ull,
                                       0x4028000000000000ull, 0x402e000000000000ull};
    constexpr uint32_t single_numerators[] = {0x40c00000, 0x41100000, 0x41400000, 0x41700000};
    constexpr uint64_t values[] = {0x4000000000000000ull, 0x4008000000000000ull,
                                   0x4010000000000000ull, 0x4014000000000000ull};
    constexpr uint32_t single_values[] = {0x40000000, 0x40400000, 0x40800000, 0x40a00000};
    const bool single = (i & 1u) != 0;
    operations.push_back(h->Op(i, kDiv, single,
                              single ? BoxSingle(single_numerators[i]) : numerators[i],
                              single ? BoxSingle(0x40400000) : 0x4008000000000000ull,
                              single ? BoxSingle(single_values[i]) : values[i], 0));
    h->Check(h->Cycle(&operations.back()).ready,
             "capacity: every configured engine accepts an operation before any division completes");
  }
  Request extra = h->Op(6, kLess, true, BoxSingle(0x7f800001), BoxSingle(0x3f800000), 0, kNv);
  extra.dst_fp = false;
  extra.id.tag = 0;  // Integer rd=x0 still requires a flags-bearing ROB completion.
  h->Check(!h->Cycle(&extra).ready, "capacity: a full engine bank refuses rather than loses a request");
  const Observation first = h->WaitResult();
  h->Hold(first, kHoldCycles, "capacity simultaneous completions");

  std::vector<bool> seen(operations.size(), false);
  auto record = [&](const Observation& o) {
    for (size_t i = 0; i < operations.size(); ++i) {
      if (o.id.rob == operations[i].id.rob) {
        h->Check(!seen[i], "capacity: each occupied engine publishes exactly once");
        h->Result(o, operations[i], "capacity engine " + std::to_string(i));
        seen[i] = true;
        return;
      }
    }
    h->Check(false, "capacity: writeback must belong to an accepted operation");
  };
  record(h->Cycle(nullptr, true));
  h->Check(h->Cycle(&extra).ready, "reuse: a consumed engine can accept while other results stall");
  bool extra_seen = false;
  for (unsigned i = 0; i < h->engines(); ++i) {
    const Observation o = h->WaitResult();
    if (o.id.rob == extra.id.rob && o.id.rob_gen == extra.id.rob_gen) {
      h->Check(!extra_seen, "reuse: a destination-less operation publishes once");
      h->Result(o, extra, "reused engine integer comparison");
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
}

// The FP unit's cancellation contract, and the oracle for the control runner's
// MOSAIC_CORE_MUTANT_FP_SQUASH_WRITES, which runs against this case
// (fp.engine_arbitration) -- not against the integrated core case: the core's
// redundant WB guards legally reject a late result even where this
// cancellation was removed, so only these ports can prove the mechanism.
// Exact scope exercised below: cancelling an executing operation, invalidating
// a held result, cancellation winning over a simultaneous request and WB
// handshake, and recovery onto a new generation with the cancelled slot's
// identity.
void FlushAndRecovery(Harness* h) {
  h->Reset();
  const Request long_op = h->Op(3, kDiv, false, 0x3ff0000000000000ull, 0,
                                0x7ff0000000000000ull, kDz);
  const Request half = h->Op(12, kHalfFromSingle, true, BoxSingle(0x3fc00000), 0,
                             0xffffffffffff3e00ull, 0);  // exact 1.5 in half precision
  h->Check(h->Cycle(&long_op).ready, "flush: long operation is executing");
  if (h->engines() > 1) {
    h->Check(h->Cycle(&half).ready, "flush: another engine accepts a half conversion");
    h->Result(h->WaitResult(), half, "half result held beside executing division");
  }
  const Observation killed = h->Cycle(&half, true, true);
  h->Check(!killed.ready && !killed.valid,
           "FP_ENGINE_CANCEL: cancellation wins over simultaneous request and WB handshakes");
  h->Quiet("FP_ENGINE_CANCEL: flush of executing and held operations");

  // Independently cancel a held result in singleton builds too. The post-flush
  // operation reuses its identity slot with a new generation and different format.
  h->Check(h->Cycle(&half).ready, "held flush: half conversion is accepted");
  const Observation held = h->WaitResult();
  h->Result(held, half, "held half completion");
  h->Hold(held, 3, "held half backpressure");
  h->Check(!h->Cycle(nullptr, true, true).valid, "held flush: no WB is published in cancellation cycle");
  h->Quiet("held flush drain");

  Request recovery = h->Op(13, kAdd, true, BoxSingle(0x3f800000), BoxSingle(0x33800000),
                           BoxSingle(0x3f800001), kNx);
  recovery.id.rob = half.id.rob;
  recovery.id.rob_gen = half.id.rob_gen ^ 1u;
  recovery.rm = 7;
  recovery.frm = 3;  // Dynamic RUP rounds 1 + 2^-24 to the next single.
  h->Check(h->Cycle(&recovery).ready, "recovery: flushed bank accepts a new generation");
  h->Result(h->WaitResult(), recovery, "post-flush dynamic rounding");
  h->Consume(recovery, "post-flush result");
  const Request unboxed = h->Op(14, kAdd, true, 0x000000003f800000ull, BoxSingle(0x3f800000),
                                BoxSingle(0x7fc00000), 0);
  h->Check(h->Cycle(&unboxed).ready, "unboxing: a new operand is accepted after flush recovery");
  h->Result(h->WaitResult(), unboxed, "unboxed operand becomes canonical quiet NaN");
  h->Consume(unboxed, "unboxed result");
  h->Quiet("recovery drain");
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
  Vmosaic_fp_unit_tb dut;
  Harness h(&dut, &reporter, options.max_cycles);
  bool completed = false;
  std::string detail;
  try {
    h.Reset();
    h.Configure();
    Overlap(&h);
    CapacityAndReuse(&h);
    FlushAndRecovery(&h);
    completed = true;
    detail = "engines=" + std::to_string(h.engines()) + " overlap, arbitration, backpressure, flush";
  } catch (const Failure& failure) {
    reporter.Mismatch(failure.what, "FP engine ownership contract", "contract violated");
    detail = failure.what;
  }
  dut.final();
  return reporter.Finish(completed && reporter.failures() == 0 ? "PASS" : "FAIL", detail);
}
