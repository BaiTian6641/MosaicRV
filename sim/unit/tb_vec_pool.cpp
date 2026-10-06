// Isolated consumer of the real pool and shared VRF. No DIEL fixture changes.
// Architectural-byte checks precede observability checks, including controls.
#include <verilated.h>
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <exception>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>
#include "sim_common.h"
#include "Vmosaic_vec_pool_tb.h"
#include "mosaic_platform.h"

namespace {
using Bytes = std::array<uint8_t, 16>;
using mosaic::PackedField;
struct Packet {
  uint64_t index, data, gen, rob, uop;
  bool operator==(const Packet& p) const {
    return index == p.index && data == p.data && gen == p.gen &&
           rob == p.rob && uop == p.uop;
  }
};
struct Run {
  uint64_t begin = 0, cycles = 0;
  unsigned max_reads = 0, max_requests = 0, max_responses = 0;
  unsigned max_writes = 0, max_completions = 0;
  unsigned read_slots = 0, request_slots = 0, response_slots = 0;
  bool done = false, illegal = false, trap = false, resize_sent = false;
  bool stale_injected = false;
  unsigned expected_slots = 1, snapshot_quota = 1;
  bool fp = false;
  std::array<bool, 8> held{};
  std::array<Packet, 8> held_packet{};
  std::vector<Packet> packets;
  std::vector<std::string> errors;
};
struct Bus {
  bool rd_gnt = false, wr_gnt = false, rd_rsp = false, done = false;
  uint64_t rd_data = 0;
  unsigned numeric_requests = 0;
};
unsigned Count(unsigned bits) {
  unsigned n = 0;
  while (bits) { n += bits & 1; bits >>= 1; }
  return n;
}
uint64_t WidthMask(unsigned width) {
  return width >= 64 ? UINT64_MAX : ((UINT64_C(1) << width) - 1);
}
Bytes Pattern(unsigned seed) {
  Bytes b{};
  for (unsigned i = 0; i < b.size(); ++i) b[i] = uint8_t(seed + 7 * i);
  return b;
}
void Word(Bytes* b, unsigned element, uint32_t word) {
  for (unsigned i = 0; i < 4; ++i) (*b)[4 * element + i] = uint8_t(word >> (8 * i));
}

class Consumer {
 public:
  Consumer(Vmosaic_vec_pool_tb* d, mosaic::Reporter* rep, uint64_t limit)
      : d_(d), rep_(rep), limit_(limit) {
    d_->clk = 0; d_->rst = 1;
    d_->flush_i = 0; d_->commit_valid_i = 0; d_->quota_i = 1;
    d_->cfg_vtype_i = 0; d_->cfg_vl_i = 0; d_->cfg_vstart_i = 0;
    d_->exec_valid_i = 0; d_->exec_fp_i = 0; d_->exec_family_i = 0;
    d_->exec_op_i = 0; d_->exec_form_i = 0; d_->exec_vd_i = 0;
    d_->exec_vs1_i = 0; d_->exec_vs2_i = 0; d_->exec_scalar_i = 0;
    d_->exec_mask_en_i = 0; d_->exec_gen_i = 0;
    d_->exec_rob_index_i = 3; d_->exec_uop_index_i = 1;
    d_->comp_ready_i = 0; d_->mem_owner_i = 0;
    d_->mem_rd_valid_i = 0; d_->mem_wr_valid_i = 0;
    d_->mem_base_i = 0; d_->mem_elem_i = 0; d_->mem_sew_i = 3;
    d_->mem_wr_data_i = 0; d_->stale_valid_i = 0;
    d_->stale_tag_i = 0; d_->stale_data_i = 0;
    for (int i = 0; i < 4; ++i) Step();
    d_->rst = 0; Step();
    slots = MOSAIC_CFG_VEC_UNITS * MOSAIC_CFG_VEC_LANES;
    if (slots < 1 || slots > 8) throw std::runtime_error("unsupported fixture slot count");
    d_->comp_ready_i = AllSlots();
  }

  Bus Step(Run* run = nullptr) {
    if (clock_.cycle() >= limit_) throw std::runtime_error("pool consumer cycle limit");
    d_->clk = 0; d_->eval();
    Bus b;
    b.rd_gnt = d_->mem_rd_gnt_o; b.wr_gnt = d_->mem_wr_gnt_o;
    b.rd_rsp = d_->mem_rd_rsp_valid_o; b.rd_data = d_->mem_rd_rsp_data_o;
    b.numeric_requests = d_->numeric_req_o;
    if (run) {
      unsigned reads = d_->pool_rd_valid_o & d_->pool_rd_gnt_o;
      run->max_reads = std::max(run->max_reads, Count(reads));
      run->read_slots |= reads;
      run->max_writes = std::max(run->max_writes,
          Count(d_->pool_wr_valid_o & d_->pool_wr_gnt_o));
      run->max_completions = std::max(run->max_completions, Count(d_->comp_valid_o));
      run->max_requests = std::max(run->max_requests, Count(d_->numeric_req_o));
      run->max_responses = std::max(run->max_responses, Count(d_->numeric_rsp_o));
      run->request_slots |= d_->numeric_req_o;
      run->response_slots |= d_->numeric_rsp_o;
      run->stale_injected |= d_->stale_injected_o;
      run->illegal |= d_->exec_illegal_o;
      run->trap |= d_->exec_trap_o;
      if (d_->exec_busy_o && d_->active_slots_o != run->snapshot_quota)
        run->errors.push_back("quota snapshot changed before macro boundary");
      if ((reads | d_->pool_wr_valid_o | d_->numeric_req_o) >> run->expected_slots)
        run->errors.push_back("slot outside launch quota performed real work");
      for (unsigned s = 0; s < slots; ++s) {
        bool valid = (d_->comp_valid_o >> s) & 1;
        Packet p{PackedField(d_->comp_index_o, s, 7),
                 PackedField(d_->comp_data_o, s, 64),
                 PackedField(d_->comp_gen_o, s, d_->o_gen_w),
                 PackedField(d_->comp_rob_index_o, s, d_->o_rob_w),
                 PackedField(d_->comp_uop_index_o, s, d_->o_uop_w)};
        if (run->held[s] && (!valid || !(p == run->held_packet[s])))
          run->errors.push_back("completion packet changed while consumer not ready");
        if (valid && ((d_->comp_ready_i >> s) & 1)) run->packets.push_back(p);
        run->held[s] = valid && !((d_->comp_ready_i >> s) & 1);
        run->held_packet[s] = p;
      }
    }
    d_->clk = 1; d_->eval();
    b.done = d_->exec_done_o;
    if (run) {
      run->done |= b.done;
      run->illegal |= d_->exec_illegal_o;
      run->trap |= d_->exec_trap_o;
    }
    d_->clk = 0; d_->eval();
    clock_.Tick();
    return b;
  }

  unsigned AllSlots() const { return (1u << slots) - 1; }
  void Write(unsigned reg, const Bytes& bytes) {
    if (d_->exec_busy_o) throw std::runtime_error("initialization while pool busy");
    d_->mem_owner_i = 1; d_->mem_base_i = reg; d_->mem_sew_i = 3;
    for (unsigned e = 0; e < bytes.size(); ++e) {
      d_->mem_elem_i = e; d_->mem_wr_data_i = bytes[e]; d_->mem_wr_valid_i = 1;
      unsigned retry = 0;
      while (!Step().wr_gnt) if (++retry > 32) throw std::runtime_error("VRF init grant timeout");
      d_->mem_wr_valid_i = 0;
    }
    Step(); d_->mem_owner_i = 0; Step();
  }
  Bytes Read(unsigned reg) {
    if (d_->exec_busy_o) throw std::runtime_error("readback while pool busy");
    Bytes result{};
    d_->mem_owner_i = 1; d_->mem_base_i = reg; d_->mem_sew_i = 3;
    for (unsigned e = 0; e < result.size(); ++e) {
      d_->mem_elem_i = e; d_->mem_rd_valid_i = 1;
      unsigned retry = 0;
      while (!Step().rd_gnt) if (++retry > 32) throw std::runtime_error("VRF read grant timeout");
      d_->mem_rd_valid_i = 0;
      Bus b;
      do {
        b = Step();
        if (++retry > 64) throw std::runtime_error("VRF read response timeout");
      } while (!b.rd_rsp);
      result[e] = uint8_t(b.rd_data);
    }
    Step(); d_->mem_owner_i = 0; Step();
    return result;
  }
  void CheckBytes(const std::string& name, unsigned reg, const Bytes& expected) {
    Bytes actual = Read(reg);
    for (unsigned i = 0; i < expected.size(); ++i) {
      rep_->Check(actual[i] == expected[i], name + ": architectural-byte v" +
                  std::to_string(reg) + "[" + std::to_string(i) + "] expected=" +
                  mosaic::Hex(expected[i], 2) + " actual=" + mosaic::Hex(actual[i], 2));
    }
  }

  Run Launch(bool fp, unsigned family, unsigned op, unsigned vd, unsigned vs1,
             unsigned vs2, unsigned sew_field, unsigned vl, unsigned start,
             bool masked, unsigned policy, unsigned quota, unsigned effective_slots,
             unsigned form = 0) {
    if (d_->exec_busy_o) throw std::runtime_error("launch while pool busy");
    d_->mem_owner_i = 0;
    d_->quota_i = quota; d_->cfg_vtype_i = (sew_field << 3) | policy;
    d_->cfg_vl_i = vl; d_->cfg_vstart_i = start;
    d_->exec_fp_i = fp; d_->exec_family_i = family; d_->exec_op_i = op;
    // The instruction form is part of the macro: form 0 is .vv (both sources
    // are vector registers), form 1 is .vf/.vx (the scalar travels
    // exec_scalar_i). It must be driven per launch like every other payload
    // field -- a stale form silently retargets the operand mux.
    d_->exec_form_i = form;
    d_->exec_vd_i = vd; d_->exec_vs1_i = vs1; d_->exec_vs2_i = vs2;
    d_->exec_mask_en_i = masked;
    d_->exec_gen_i = (++generation_) & WidthMask(d_->o_gen_w);
    d_->comp_ready_i = AllSlots();
    Run run; run.begin = clock_.cycle(); run.expected_slots = effective_slots;
    run.snapshot_quota = std::max(1u, std::min(quota, slots));
    run.fp = fp;
    d_->exec_valid_i = 1; Step(&run); d_->exec_valid_i = 0;
    return run;
  }
  void Finish(Run* run, int resize = -1, bool inject_stale = false) {
    unsigned n = 0;
    while (!run->done && n < 12000) {
      // Independently backpressure packets; every fifth cycle accepts all slots.
      d_->comp_ready_i = (n % 5 == 0) ? AllSlots() :
          ((n & 1) ? (0x55u & AllSlots()) : 0);
      if (resize >= 0 && run->read_slots && !run->resize_sent) {
        d_->quota_i = unsigned(resize); run->resize_sent = true;
      }
      d_->stale_valid_i = inject_stale && n < 16;
      Step(run); ++n;
    }
    d_->stale_valid_i = 0; d_->comp_ready_i = AllSlots();
    run->cycles = clock_.cycle() - run->begin;
    if (!run->done) throw std::runtime_error("pool completion timeout");
    Step();
  }
  void CheckRun(const std::string& name, const Run& run,
                const std::set<unsigned>& expected_indices, bool concurrent) {
    rep_->Check(run.done && !run.illegal && !run.trap, name + ": legal macro completed");
    std::set<unsigned> seen;
    for (const auto& p : run.packets) {
      rep_->Check(p.gen == d_->exec_gen_i && p.rob == 3 && p.uop == 1,
                  name + ": accepted producer identity is current macro");
      rep_->Check(seen.insert(unsigned(p.index)).second, name + ": duplicate producer index");
    }
    rep_->Check(seen == expected_indices, name + ": only genuine active producer packets below vl");
    for (const auto& error : run.errors) rep_->Check(false, name + ": " + error);
    if (concurrent) {
      rep_->Check(run.max_reads > 1, name + ": simultaneous genuine granted VRF reads");
      if (run.fp) {
        rep_->Check(run.max_requests > 1, name + ": simultaneous numeric engine requests");
        rep_->Check(run.max_responses > 1, name + ": simultaneous numeric engine completions");
        unsigned live_slots = std::min(run.expected_slots, unsigned(expected_indices.size()));
        unsigned expected = (1u << live_slots) - 1;
        rep_->Check((run.request_slots & expected) == expected &&
                    (run.response_slots & expected) == expected,
                    name + ": every physical active slot computes and completes");
      } else {
        unsigned expected = (1u << run.expected_slots) - 1;
        rep_->Check((run.read_slots & expected) == expected,
                    name + ": every physical active slot issues operands");
      }
    }
    std::printf("POOL scenario=%s E=%u L=%u S=%u active=%u cycles=%llu rd_concurrent=%u "
                "wr_concurrent=%u producer_completions=%u numeric_requests=%u numeric_completions=%u "
                "request_slots=0x%x response_slots=0x%x\n",
                name.c_str(), d_->o_units, d_->o_lanes, slots, run.expected_slots,
                static_cast<unsigned long long>(run.cycles), run.max_reads,
                run.max_writes, run.max_completions, run.max_requests, run.max_responses,
                run.request_slots, run.response_slots);
  }
  void Commit() { d_->commit_valid_i = 1; Step(); d_->commit_valid_i = 0; Step(); }
  unsigned slots = 1;
 private:
  Vmosaic_vec_pool_tb* d_;
  mosaic::Reporter* rep_;
  uint64_t limit_, generation_ = 0;
  mosaic::ClockDriver clock_;
};

std::set<unsigned> Range(unsigned n) {
  std::set<unsigned> r;
  for (unsigned i = 0; i < n; ++i) r.insert(i);
  return r;
}

void Alias(Consumer* c, Vmosaic_vec_pool_tb* d, mosaic::Reporter* rep) {
  const Bytes src = Pattern(17), rhs = Pattern(41);
  Bytes expected{};
  for (unsigned i = 0; i < 16; ++i) expected[i] = uint8_t(src[i] + rhs[i]);
  uint64_t serial_cycles = 0, parallel_cycles = 0;
  for (unsigned phase = 0; phase < 4; ++phase) {
    unsigned quota = phase == 0 || phase == 3 ? 1 : c->slots;
    int resize = phase == 2 ? 1 : (phase == 3 ? int(c->slots) : -1);
    std::string name = phase == 0 ? "alias-vadd-quota1" : phase == 1 ? "alias-vadd-full" :
                       phase == 2 ? "alias-vadd-shrink-deferred" : "alias-vadd-expand-deferred";
    c->Write(4, src); c->Write(2, rhs);
    Run run = c->Launch(false, 0, 0, 4, 2, 4, 0, 16, 0, false, 0, quota, quota);
    c->Finish(&run, resize);
    c->CheckBytes(name, 4, expected);
    c->CheckBytes(name + "-source-preserved", 2, rhs);
    c->CheckRun(name, run, Range(16), quota > 1);
    if (phase == 0) serial_cycles = run.cycles;
    if (phase == 1) parallel_cycles = run.cycles;
  }
  if (c->slots > 1)
    rep->Check(parallel_cycles < serial_cycles, "alias-vadd: full quota improves actual execution cycles");
  // Launch without any quota change: the prior expansion takes effect now.
  c->Write(4, src);
  Run next = c->Launch(false, 0, 0, 4, 2, 4, 0, 16, 0, false, 0,
                       d->quota_i, c->slots);
  c->Finish(&next); c->CheckBytes("quota-next-macro", 4, expected);
  c->CheckRun("quota-next-macro", next, Range(16), c->slots > 1);
}

void IntegerWords(Consumer* c, mosaic::Reporter* rep) {
  Bytes src{}, rhs{}, expected{};
  for (unsigned e = 0; e < 4; ++e) {
    const uint32_t a = UINT32_C(0xf1000301) + UINT32_C(0x00112233) * e;
    const uint32_t b = UINT32_C(0x23000017) + UINT32_C(0x00010203) * e;
    Word(&src, e, a); Word(&rhs, e, b); Word(&expected, e, a + b);
  }
  c->Write(4, src); c->Write(2, rhs);
  const unsigned active = std::min(c->slots, 4u);
  Run run = c->Launch(false, 0, 0, 4, 2, 4, 2, 4, 0, false, 0, c->slots, active);
  c->Finish(&run);
  c->CheckBytes("integer-e32-alias-wave", 4, expected);
  c->CheckBytes("integer-e32-source-preserved", 2, rhs);
  c->CheckRun("integer-e32-alias-wave", run, Range(4), c->slots > 1);
  if (c->slots > 1) {
    rep->Check(run.max_writes > 1, "integer-e32: simultaneous real VRF writes");
    rep->Check(run.max_completions > 1, "integer-e32: independent producer completions overlap");
  }
}

void MaskDestination(Consumer* c) {
  Bytes a = Pattern(51), b = Pattern(91), old = Pattern(160);
  a[0] = b[0]; a[1] = b[1]; old[0] = 0xa0;
  Bytes expected = old; expected[0] = 0xa3;
  c->Write(4, a); c->Write(2, b); c->Write(6, old);
  Run run = c->Launch(false, 8, 0, 6, 2, 4, 0, 2, 0, false, 0, c->slots, 1);
  c->Finish(&run);
  c->CheckBytes("mask-destination-two-bits-same-byte-serial", 6, expected);
  c->CheckRun("mask-destination-two-bits-same-byte-serial", run, Range(2), false);
}

void Policies(Consumer* c) {
  Bytes a = Pattern(7), b = Pattern(113), old = Pattern(192), mask{};
  constexpr unsigned mask_bits = 0xa55a;
  mask[0] = uint8_t(mask_bits); mask[1] = uint8_t(mask_bits >> 8);
  for (unsigned policy : {0u, 0xc0u}) {
    Bytes expected = old;
    std::set<unsigned> packets;
    for (unsigned e = 2; e < 16; ++e) {
      bool active = e < 11 && ((mask_bits >> e) & 1);
      if (active) { expected[e] = uint8_t(a[e] + b[e]); packets.insert(e); }
      else if (policy) expected[e] = 0xff;
    }
    c->Write(0, mask); c->Write(4, a); c->Write(2, b); c->Write(6, old);
    std::string name = policy ? "prestart-masked-tail-agnostic" : "prestart-masked-tail-undisturbed";
    Run run = c->Launch(false, 0, 0, 6, 2, 4, 0, 11, 2, true, policy, c->slots, c->slots);
    c->Finish(&run); c->CheckBytes(name, 6, expected);
    c->CheckRun(name, run, packets, false);
  }
}

void FlushRelaunch(Consumer* c, Vmosaic_vec_pool_tb* d, mosaic::Reporter* rep) {
  Bytes a{}, b{};
  for (unsigned i = 0; i < 4; ++i) { Word(&a, i, 0x3f800000); Word(&b, i, 0x40400000); }
  c->Write(4, a); c->Write(2, b); c->Write(6, Pattern(201));
  Run discarded = c->Launch(true, 0, 4, 6, 2, 4, 2, 4, 0, false, 0, c->slots, c->slots);
  bool observed_old_read = false;
  uint16_t old_tag = 0;
  for (unsigned i = 0; i < 200 && !discarded.request_slots; ++i) {
    d->clk = 0; d->eval();
    if ((d->pool_rd_valid_o & d->pool_rd_gnt_o) & 1) {
      old_tag = d->pool_rd_tag0_o; observed_old_read = true;
    }
    c->Step(&discarded);
  }
  rep->Check(discarded.request_slots != 0 && observed_old_read,
             "flush: real FP request and source transaction in flight");
  d->flush_i = 1; c->Step(); d->flush_i = 0; c->Step();
  rep->Check(!d->exec_busy_o && d->fflags_pending_o == 0 && d->fflags_arch_o == 0,
             "flush: squashed macro contributes no pending or architectural flags");
  Bytes src = Pattern(23), rhs = Pattern(71), expected{};
  for (unsigned i = 0; i < 16; ++i) expected[i] = uint8_t(src[i] + rhs[i]);
  c->Write(4, src); c->Write(2, rhs); c->Write(6, Pattern(201));
  d->stale_tag_i = old_tag; d->stale_data_i = UINT64_C(0xdeadbeefbad0cafe);
  Run live = c->Launch(false, 0, 0, 6, 2, 4, 0, 16, 0, false, 0, c->slots, c->slots);
  c->Finish(&live, -1, true);
  // Longer than the scalar division response latency: no late write may survive.
  for (unsigned i = 0; i < 80; ++i) c->Step(&live);
  c->CheckBytes("flush-relaunch-stale-response", 6, expected);
  c->CheckRun("flush-relaunch-stale-response", live, Range(16), c->slots > 1);
  rep->Check(live.stale_injected, "flush: replayed observed old-epoch VRF response");
  rep->Check(d->fflags_arch_o == 0 && d->fflags_pending_o == 0,
             "flush: stale numeric completion contributes no flags");
}

void FloatingPoint(Consumer* c, Vmosaic_vec_pool_tb* d, mosaic::Reporter* rep) {
  Bytes a{}, b{}, expected{}, mask{};
  // Exact finite sums, overflow+inexact and signalling-NaN invalid.
  const uint32_t lhs[4] = {0x3fc00000, 0xc0000000, 0x7f7fffff, 0x7f800001};
  const uint32_t rhs[4] = {0x40100000, 0x3f000000, 0x7f7fffff, 0x3f800000};
  const uint32_t sum[4] = {0x40700000, 0xbfc00000, 0x7f800000, 0x7fc00000};
  for (unsigned i = 0; i < 4; ++i) { Word(&a, i, lhs[i]); Word(&b, i, rhs[i]); Word(&expected, i, sum[i]); }
  c->Write(4, a); c->Write(2, b); c->Write(6, Pattern(209));
  Run run = c->Launch(true, 0, 0, 6, 2, 4, 2, 4, 0, false, 0, c->slots, c->slots);
  c->Finish(&run); c->CheckBytes("fp-add-numeric-results", 6, expected);
  // With S>4 only the four real elements issue numeric work.
  c->CheckRun("fp-add-numeric-results", run, Range(4), c->slots > 1);
  rep->Check(d->fflags_pending_o == 0x15 && d->fflags_arch_o == 0,
             "fp-add: NV|OF|NX pending, not architectural before commit");
  c->Commit();
  rep->Check(d->fflags_arch_o == 0x15, "fp-add: numeric flags become architectural on commit");
  Bytes old = Pattern(177); expected = old; mask[0] = 3;
  Word(&expected, 0, sum[0]); Word(&expected, 1, sum[1]);
  c->Write(0, mask); c->Write(6, old);
  Run masked = c->Launch(true, 0, 0, 6, 2, 4, 2, 4, 0, true, 0, c->slots, c->slots);
  c->Finish(&masked); c->CheckBytes("fp-masked-exceptions-no-write", 6, expected);
  c->CheckRun("fp-masked-exceptions-no-write", masked, Range(2), false);
  rep->Check(d->fflags_pending_o == 0, "fp-masked: inactive overflow/sNaN contribute no flags");
  c->Commit(); rep->Check(d->fflags_arch_o == 0x15, "fp-masked: architectural flags unchanged");
}

// The new floating-point families routed through the pool's wave path: every
// physical active slot computes its own element on its own numeric engine,
// completions pool per slot (and hold stable under backpressure), an exact
// vd/source overlap stays exact across the wave barrier, a mid-macro flush
// cancels every slot, and the aggregate flag is the active elements' union.
void NewFpPool(Consumer* c, Vmosaic_vec_pool_tb* d, mosaic::Reporter* rep) {
  // (1) vfmacc.vv wave with vd == vs2: the accumulator form reads its own
  // destination element before any slot writes, so the overlap stays exact.
  // e0..e2 are exact sums; e3's addend is a signalling NaN -> canonical NaN.
  {
    Bytes b{}, src{}, old{}, expected{};
    Word(&b, 0, 0x3F800000); Word(&b, 1, 0x40000000);      // 1.0 2.0
    Word(&b, 2, 0x40400000); Word(&b, 3, 0x3FC00000);      // 3.0 1.5
    Word(&src, 0, 0x40000000); Word(&src, 1, 0x40400000);  // 2.0 3.0
    Word(&src, 2, 0x40800000); Word(&src, 3, 0x3F800000);  // 4.0 1.0
    Word(&old, 0, 0x40400000); Word(&old, 1, 0x3F800000);  // 3.0 1.0
    Word(&old, 2, 0x40200000); Word(&old, 3, 0x7FA00000);  // 2.5 sNaN
    // vfmacc: vd[i] = +(vs1[i] * vs2[i]) + vd[i], with vd == vs2, so the
    // element is src*old + old: 2*3+3 = 9, 3*1+1 = 4, 4*2.5+2.5 = 12.5, and
    // 1*1.5 + sNaN is the canonical NaN with NV.
    Word(&expected, 0, 0x41100000); Word(&expected, 1, 0x40800000);
    Word(&expected, 2, 0x41480000); Word(&expected, 3, 0x7FC00000);
    c->Write(2, src); c->Write(4, old);
    const uint32_t arch0 = d->fflags_arch_o;
    Run run = c->Launch(true, 11, 0, 4, 2, 4, 2, 4, 0, false, 0, c->slots, c->slots);
    c->Finish(&run);
    c->CheckBytes("fp-fma-wave-overlap", 4, expected);
    c->CheckRun("fp-fma-wave-overlap", run, Range(4), c->slots > 1);
    rep->Check(d->fflags_pending_o == 0x10 && d->fflags_arch_o == arch0,
               "fp-fma-wave: the sNaN addend's NV is pending, not architectural");
    c->Commit();
    rep->Check(d->fflags_arch_o == (arch0 | UINT32_C(0x10)),
               "fp-fma-wave: the pooled macro's NV becomes architectural on commit");
  }

  // (1b) vfwadd.vf wave: the boxed f-register scalar rides exec_scalar_i and
  // the promotion sub-op runs on every active slot's own engine.
  {
    Bytes x{}, lo{}, hi{};
    Word(&x, 0, 0x40400000); Word(&x, 1, 0x40800000);      // 3.0 4.0
    Word(&x, 2, 0xBF800000); Word(&x, 3, 0x40000000);      // -1.0 2.0
    Word(&lo, 0, 0x00000000); Word(&lo, 1, 0x40120000);    // +4.5
    Word(&lo, 2, 0x00000000); Word(&lo, 3, 0x40160000);    // +5.5
    Word(&hi, 0, 0x00000000); Word(&hi, 1, 0x3FE00000);    // +0.5
    Word(&hi, 2, 0x00000000); Word(&hi, 3, 0x400C0000);    // +3.5
    c->Write(2, x); c->Write(4, Pattern(237)); c->Write(5, Pattern(239));
    d->exec_scalar_i = UINT64_C(0xFFFFFFFF3FC00000);       // boxed 1.5
    Run run = c->Launch(true, 14, 0, 4, 2, 2, 2, 4, 0, false, 0, c->slots,
                        c->slots, 1);
    c->Finish(&run);
    d->exec_scalar_i = 0;
    c->CheckBytes("fp-widearith-vf-wave-lo", 4, lo);
    c->CheckBytes("fp-widearith-vf-wave-hi", 5, hi);
    c->CheckRun("fp-widearith-vf-wave", run, Range(4), c->slots > 1);
    rep->Check(d->fflags_pending_o == 0,
               "fp-widearith-vf-wave: exact promotion and adds raise no flags");
    c->Commit();
  }

  // (1c) the signalling-NaN scalar: the box passes it through, the promotion
  // raises the macro's only flag, and every element reads the canonical NaN.
  {
    Bytes x{}, lo{}, hi{};
    Word(&x, 0, 0x3F800000); Word(&x, 1, 0x40000000);
    Word(&x, 2, 0x40400000); Word(&x, 3, 0x40800000);
    Word(&lo, 0, 0x00000000); Word(&lo, 1, 0x7FF80000);
    Word(&lo, 2, 0x00000000); Word(&lo, 3, 0x7FF80000);
    Word(&hi, 0, 0x00000000); Word(&hi, 1, 0x7FF80000);
    Word(&hi, 2, 0x00000000); Word(&hi, 3, 0x7FF80000);
    c->Write(2, x); c->Write(4, Pattern(243)); c->Write(5, Pattern(245));
    const uint32_t arch0 = d->fflags_arch_o;
    d->exec_scalar_i = UINT64_C(0xFFFFFFFF7FA00000);       // boxed sNaN
    Run run = c->Launch(true, 14, 0, 4, 2, 2, 2, 4, 0, false, 0, c->slots,
                        c->slots, 1);
    c->Finish(&run);
    d->exec_scalar_i = 0;
    c->CheckBytes("fp-widearith-vf-snan-lo", 4, lo);
    c->CheckBytes("fp-widearith-vf-snan-hi", 5, hi);
    c->CheckRun("fp-widearith-vf-snan", run, Range(4), c->slots > 1);
    rep->Check(d->fflags_pending_o == 0x10 && d->fflags_arch_o == arch0,
               "fp-widearith-vf-snan: the promoted sNaN's NV is pending, not architectural");
    c->Commit();
    rep->Check(d->fflags_arch_o == (arch0 | UINT32_C(0x10)),
               "fp-widearith-vf-snan: the pooled NV becomes architectural on commit");
  }

  // (2) vfsqrt.v wave: exact roots answer exactly under any rounding mode and
  // the negative element is invalid; the four slots answer independently.
  {
    Bytes x{}, expected{};
    Word(&x, 0, 0x40800000); Word(&x, 1, 0x41100000);      // 4 9
    Word(&x, 2, 0x41800000); Word(&x, 3, 0xC0400000);      // 16 -3
    Word(&expected, 0, 0x40000000); Word(&expected, 1, 0x40400000);
    Word(&expected, 2, 0x40800000); Word(&expected, 3, 0x7FC00000);
    c->Write(2, x); c->Write(4, Pattern(233));
    const uint32_t arch0 = d->fflags_arch_o;
    Run run = c->Launch(true, 10, 0, 4, 2, 2, 2, 4, 0, false, 0, c->slots, c->slots);
    c->Finish(&run);
    c->CheckBytes("fp-sqrt-wave", 4, expected);
    c->CheckRun("fp-sqrt-wave", run, Range(4), c->slots > 1);
    rep->Check(d->fflags_pending_o == 0x10 && d->fflags_arch_o == arch0,
               "fp-sqrt-wave: the negative element's NV is pending, not architectural");
    c->Commit();
    rep->Check(d->fflags_arch_o == (arch0 | UINT32_C(0x10)),
               "fp-sqrt-wave: commit publishes the pooled NV");
  }

  // (3) vfwadd.vv wave: the widening destination spans two registers, the
  // promoted arithmetic is exact, and the sNaN element is the macro's NV.
  {
    Bytes x{}, y{}, lo{}, hi{};
    Word(&x, 0, 0x3F800000); Word(&x, 1, 0x40000000);      // 1.0 2.0
    Word(&x, 2, 0xBF800000); Word(&x, 3, 0x7FA00000);      // -1.0 sNaN
    Word(&y, 0, 0x40000000); Word(&y, 1, 0x40080000);      // 2.0 2.125
    Word(&y, 2, 0xC0600000); Word(&y, 3, 0x3F800000);      // -3.5 1.0
    Word(&lo, 0, 0x00000000); Word(&lo, 1, 0x40080000);    // +3.0
    Word(&lo, 2, 0x00000000); Word(&lo, 3, 0x40108000);    // +4.125
    Word(&hi, 0, 0x00000000); Word(&hi, 1, 0xC0120000);    // -4.5
    Word(&hi, 2, 0x00000000); Word(&hi, 3, 0x7FF80000);    // qNaN
    c->Write(2, x); c->Write(3, y); c->Write(4, Pattern(249)); c->Write(5, Pattern(251));
    const uint32_t arch0 = d->fflags_arch_o;
    Run run = c->Launch(true, 14, 0, 4, 3, 2, 2, 4, 0, false, 0, c->slots, c->slots);
    c->Finish(&run);
    c->CheckBytes("fp-widearith-wave-lo", 4, lo);
    c->CheckBytes("fp-widearith-wave-hi", 5, hi);
    c->CheckRun("fp-widearith-wave", run, Range(4), c->slots > 1);
    rep->Check(d->fflags_pending_o == 0x10 && d->fflags_arch_o == arch0,
               "fp-widearith-wave: the sNaN's NV is pending, not architectural");
    c->Commit();
    rep->Check(d->fflags_arch_o == (arch0 | UINT32_C(0x10)),
               "fp-widearith-wave: the pooled NV becomes architectural on commit");
  }

  // (4) vfmerge.vfm wave: the mask selects the scalar, every body element is
  // written whichever way the bit points, and the operand reads span slots.
  {
    Bytes src{}, expected{}, mask{};
    for (unsigned e = 0; e < 4; ++e) Word(&src, e, 0x40490FDBu + e);
    Word(&expected, 0, 0x3F800000); Word(&expected, 1, 0x40490FDCu);
    Word(&expected, 2, 0x3F800000); Word(&expected, 3, 0x40490FDEu);
    mask[0] = 0x05;                        // bits 0 and 2 select the scalar
    c->Write(0, mask); c->Write(2, src); c->Write(4, Pattern(253));
    d->exec_scalar_i = UINT64_C(0xFFFFFFFF3F800000);   // boxed 1.0
    Run run = c->Launch(true, 13, 1, 4, 2, 2, 2, 4, 0, true, 0, c->slots,
                        c->slots, 1);
    c->Finish(&run);
    d->exec_scalar_i = 0;
    c->CheckBytes("fp-merge-wave", 4, expected);
    // Raw data motion issues no numeric request and therefore no producer
    // completion packet; the routed-work proof for this family is the
    // multi-slot operand-read check below.
    c->CheckRun("fp-merge-wave", run, {}, false);
    rep->Check(run.max_reads > 1 || c->slots == 1,
               "fp-merge-wave: the masked wave reads its operands from more than one slot");
  }

  // (5) cancellation: a flush while more than one slot's fsqrt is in flight
  // leaves no pending flag, no architectural flag and no result (the 58-cycle
  // square-root latency guarantees no element completes before the flush);
  // the identical macro relaunched as a fresh generation delivers the full
  // result and flags even against a replayed stale VRF response of the
  // squashed generation. Only meaningful with more than one physical slot.
  if (c->slots > 1) {
    Bytes x{}, expected{}, primed{};
    Word(&x, 0, 0x40800000); Word(&x, 1, 0x41100000);      // 4 9
    Word(&x, 2, 0x41800000); Word(&x, 3, 0xC0400000);      // 16 -3
    Word(&expected, 0, 0x40000000); Word(&expected, 1, 0x40400000);
    Word(&expected, 2, 0x40800000); Word(&expected, 3, 0x7FC00000);
    primed = Pattern(233);
    c->Write(2, x); c->Write(4, primed);
    const uint32_t arch0 = d->fflags_arch_o;
    Run aborted = c->Launch(true, 10, 0, 4, 2, 2, 2, 4, 0, false, 0, c->slots, c->slots);
    uint16_t old_tag = 0;
    bool seen_tag = false;
    unsigned n = 0;
    while (Count(aborted.request_slots) < 2 && n < 400) {
      d->clk = 0; d->eval();
      if (((d->pool_rd_valid_o & d->pool_rd_gnt_o) & 1u) && !seen_tag) {
        old_tag = d->pool_rd_tag0_o;
        seen_tag = true;
      }
      c->Step(&aborted);
      ++n;
    }
    rep->Check(Count(aborted.request_slots) >= 2,
               "fp-sqrt-cancel: more than one slot issued numeric work before the flush");
    d->flush_i = 1; c->Step(); d->flush_i = 0; c->Step();
    rep->Check(!d->exec_busy_o && d->fflags_pending_o == 0,
               "fp-sqrt-cancel: the flushed wave left no pending flag");
    rep->Check(d->fflags_arch_o == arch0,
               "fp-sqrt-cancel: the flushed wave changed no architectural flag");
    c->CheckBytes("fp-sqrt-cancel", 4, primed);   // no element of the squashed macro landed
    d->stale_tag_i = old_tag;
    d->stale_data_i = UINT64_C(0xdeadbeefbad0cafe);
    Run live = c->Launch(true, 10, 0, 4, 2, 2, 2, 4, 0, false, 0, c->slots, c->slots);
    c->Finish(&live, -1, true);
    for (unsigned i = 0; i < 80; ++i) c->Step(&live);
    d->stale_tag_i = 0; d->stale_data_i = 0;
    c->CheckBytes("fp-sqrt-relaunch", 4, expected);
    c->CheckRun("fp-sqrt-relaunch", live, Range(4), c->slots > 1);
    rep->Check(live.stale_injected,
               "fp-sqrt-relaunch: replayed the squashed generation's VRF response");
    c->Commit();
    rep->Check(d->fflags_arch_o == (arch0 | UINT32_C(0x10)),
               "fp-sqrt-relaunch: the fresh generation's NV becomes architectural");
  }
}
}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case rvv.exec_pool [--out dir] [--max-cycles n]\n%s\n",
                 argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_vec_pool_tb d;
  try {
    Consumer c(&d, &rep, options.max_cycles);
    Alias(&c, &d, &rep);
    IntegerWords(&c, &rep);
    MaskDestination(&c);
    Policies(&c);
    FlushRelaunch(&c, &d, &rep);
    FloatingPoint(&c, &d, &rep);
    NewFpPool(&c, &d, &rep);
  } catch (const std::exception& e) {
    rep.Check(false, std::string("pool consumer aborted: ") + e.what());
  }
  d.final();
  return rep.Finish(rep.failures() ? "FAIL" : "PASS", "genuine-shared-vrf E=" +
                    std::to_string(MOSAIC_CFG_VEC_UNITS) + " L=" +
                    std::to_string(MOSAIC_CFG_VEC_LANES) +
                    " VLEN=128 architectural-byte-oracle");
}
