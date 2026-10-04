// In-order retirement consumer regression. The reference is an ordered list of
// macros and architectural maps, not the RTL's slot arrays. Every elaborated
// lane is checked before the edge and architectural state is checked after it.
#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <type_traits>
#include <vector>
#include "sim_common.h"
#include "Vmosaic_retire_tb.h"

namespace {
constexpr unsigned kMaxLanes = 4;
constexpr uint32_t kMcycle = 0xb00, kMinstret = 0xb02, kMscratch = 0x340;
struct Failure { std::string what; };
void Require(bool ok, const std::string& detail) {
  if (!ok) throw Failure{detail};
}
uint32_t Mask(uint32_t value, unsigned bits) {
  return bits >= 32 ? value : value & ((1u << bits) - 1u);
}
unsigned Clog2(unsigned n) {
  unsigned bits = 0;
  for (unsigned v = n - 1; v; v >>= 1) ++bits;
  return bits;
}
template<class Port> uint32_t Word(const Port& port, unsigned lane) {
  if constexpr (std::is_integral_v<Port>) {
    return lane * 32 < sizeof(Port) * 8 ? uint32_t(port >> (lane * 32)) : 0;
  } else return port[lane];
}
template<class Port> void SetWord(Port& port, unsigned lane, uint32_t value) {
  if constexpr (std::is_integral_v<Port>) {
    const auto shift = lane * 32;
    if (shift < sizeof(Port) * 8)
      port = (port & ~(Port(0xffffffffu) << shift)) | (Port(value) << shift);
  } else port[lane] = value;
}
template<class Port> uint64_t DoubleWord(const Port& port, unsigned lane) {
  if constexpr (std::is_integral_v<Port>) return lane == 0 ? uint64_t(port) : 0;
  else return uint64_t(port[2 * lane]) | (uint64_t(port[2 * lane + 1]) << 32);
}
template<class Port> void SetDoubleWord(Port& port, unsigned lane, uint64_t value) {
  if constexpr (std::is_integral_v<Port>) { if (lane == 0) port = value; }
  else { port[2 * lane] = uint32_t(value); port[2 * lane + 1] = uint32_t(value >> 32); }
}
struct Payload {
  bool valid = false, reg_we = false, is_fp = false, csr_we = false, store = false;
  uint32_t rd = 0, csr_addr = 0, size = 0;
  uint64_t value = 0, csr_value = 0, addr = 0, data = 0, cause = 0, tval = 0;
};
struct Stim {
  bool alloc = false, alloc_exc = false, alloc_open = false;
  uint32_t tag = 0, num_uops = 1;
  uint64_t pc = 0;
  bool complete = false, cmp_exc = false, close = false;
  uint32_t index = 0, gen = 0, uop = 0;
  bool rob_flush = false, flush = false, sys_trap = false;
  uint64_t sys_cause = 0, sys_tval = 0;
  bool csr_read = false;
  uint32_t csr_addr = 0;
  std::array<Payload, kMaxLanes> pay{};
};
struct Entry {
  uint32_t slot, gen, tag, num_uops, done;
  uint64_t pc;
  bool exc, closed;
};
class Harness {
 public:
  Harness(Vmosaic_retire_tb& dut, mosaic::ClockDriver& clock, uint64_t limit)
      : d(dut), clk(clock), limit_(limit) {
    d.clk = 0; d.rst = 0; d.eval();
    width = d.o_retire_width_o; entries = d.o_rob_entries_o;
    index_bits = d.o_rob_index_w_o; gen_bits = d.o_rob_gen_w_o;
    tag_bits = d.o_tag_w_o; max_uops = d.o_max_uops_o;
    seq_bits = Clog2(2 * entries + 1);
    Require(width >= 1 && width <= kMaxLanes && entries >= width && max_uops > 0,
            "invalid retirement geometry");
    Require(gen_bits > index_bits, "ROB generation modulus must exceed live window");
  }
  void Fresh() {
    Stim idle;
    Drive(idle); d.rst = 1; d.clk = 0; d.eval();
    d.clk = 1; d.eval(); clk.Tick(); d.clk = 0; d.rst = 0; d.eval();
    queue.clear(); next_slot = 0; generation = 0;
    allocated = retired = squashed = 0; seq = minstret = mcycle = scratch = 0;
    for (unsigned a = 0; a < 32; ++a) {
      cmt_tag[0][a] = a; cmt_gen[0][a] = 0;
      cmt_tag[1][a] = cmt_gen[1][a] = 0;
    }
    Cycle(idle);
  }
  Entry Alloc(uint32_t tag, uint32_t children = 1, bool open = false, bool exc = false) {
    Entry e{next_slot, Mask(generation, gen_bits), Mask(tag, tag_bits), children, 0,
            0x80000000ull + 4ull * generation, exc, !open};
    Stim s; s.alloc = true; s.tag = tag; s.num_uops = children;
    s.pc = e.pc; s.alloc_open = open; s.alloc_exc = exc;
    Cycle(s); return e;
  }
  void Complete(const Entry& e, unsigned child = 0, bool exc = false) {
    Stim s; s.complete = true; s.index = e.slot; s.gen = e.gen;
    s.uop = child; s.cmp_exc = exc; Cycle(s);
  }
  void Close(const Entry& e) {
    Stim s; s.close = true; s.index = e.slot; s.gen = e.gen; Cycle(s);
  }
  Stim Payloads(bool same_rd = false) const {
    Stim s;
    for (unsigned lane = 0; lane < width && lane < queue.size(); ++lane) {
      auto& p = s.pay[lane]; p.valid = true; p.reg_we = true;
      p.rd = same_rd ? 20 : 5 + lane;
      p.value = 0x1122334455660000ull + queue[lane].gen;
    }
    return s;
  }
  void Cycle(const Stim& s) {
    Require(clk.cycle() < limit_, phase + ": cycle limit");
    Drive(s); d.clk = 0; d.rst = 0; d.eval();
    const std::string where = phase + ": cycle " + std::to_string(clk.cycle()) + ": ";
    auto check = [&](bool ok, const std::string& field) {
      ++comparisons; Require(ok, where + field);
    };
    const bool head_trap = !queue.empty() && queue.front().exc;
    const bool trap = head_trap || s.sys_trap;
    const bool buffer_flush = s.rob_flush || s.flush || trap;
    unsigned req_mask = 0, ack_mask = 0;
    bool prefix = true;
    for (unsigned lane = 0; lane < width; ++lane) {
      const bool valid = lane < queue.size();
      const Entry* e = valid ? &queue[lane] : nullptr;
      const bool complete = e && e->done == ExpectedMask(e->num_uops);
      const bool ready = complete && !e->exc && e->closed;
      check(bool(d.rob_head_valid_o[lane]) == valid, "head valid lane " + std::to_string(lane));
      check(bool(d.rob_head_complete_o[lane]) == complete, "head complete lane " + std::to_string(lane));
      check(bool(d.rob_head_ready_o[lane]) == ready, "head ready lane " + std::to_string(lane));
      check(bool(d.rob_head_closed_o[lane]) == bool(e && e->closed), "head closed");
      check(bool(d.rob_head_exc_o[lane]) == bool(e && e->exc), "head exception");
      check(d.rob_head_pc_o[lane] == (e ? e->pc : 0), "head PC");
      check(d.rob_head_tag_o[lane] == (e ? e->tag : 0), "head tag");
      check(d.rob_head_gen_o[lane] == (e ? e->gen : 0), "head generation");
      const bool request = prefix && valid && ready && s.pay[lane].valid &&
          !s.flush && !trap && (lane == 0 || (!s.pay[0].csr_we && !s.pay[lane].csr_we));
      const bool ack = request && !buffer_flush;
      if (request) req_mask |= 1u << lane;
      if (ack) ack_mask |= 1u << lane;
      prefix = request;
      check(Word(d.retire_req_o, lane) == unsigned(request), "request lane " + std::to_string(lane));
      check(bool(d.rob_retire_ack_o[lane]) == ack, "ack prefix");
      const bool event = ack || (lane == 0 && trap);
      const bool is_trap = lane == 0 && trap;
      const auto& p = s.pay[lane];
      check(Word(d.ev_valid_o, lane) == unsigned(event), "event valid");
      check(Word(d.ev_trap_o, lane) == unsigned(is_trap), "trap is lane0 only");
      check(Word(d.ev_seq_o, lane) == Mask(uint32_t(seq + lane), seq_bits), "event sequence");
      check(DoubleWord(d.ev_pc_o, lane) == (event && e ? e->pc : 0), "event PC order");
      const uint32_t id = e ? (Mask(e->gen, tag_bits) << tag_bits) | e->tag : 0;
      check(Word(d.ev_id_o, lane) == (event ? id : 0), "event identity");
      check(Word(d.ev_reg_we_o, lane) == unsigned(ack && p.reg_we), "event register write");
      check(Word(d.ev_csr_we_o, lane) == unsigned(ack && p.csr_we), "event CSR write");
      check(Word(d.ev_store_o, lane) == unsigned(ack && p.store), "store authorisation");
      check(Word(d.ev_rd_o, lane) == (ack ? p.rd & 31 : 0), "event rd");
      check(DoubleWord(d.ev_value_o, lane) == (ack ? p.value : 0), "event value");
      check(Word(d.ev_csr_addr_o, lane) == (ack ? p.csr_addr & 0xfff : 0), "event CSR address");
      check(DoubleWord(d.ev_csr_value_o, lane) == (ack ? p.csr_value : 0), "event CSR value");
      check(DoubleWord(d.ev_store_addr_o, lane) == (ack ? p.addr : 0), "event store address");
      check(DoubleWord(d.ev_store_data_o, lane) == (ack ? p.data : 0), "event store data");
      check(Word(d.ev_store_size_o, lane) == (ack ? p.size & 7 : 0), "event store size");
      check(DoubleWord(d.ev_trap_cause_o, lane) ==
            (is_trap ? (head_trap ? p.cause : s.sys_cause) : 0), "trap cause");
      check(DoubleWord(d.ev_trap_tval_o, lane) ==
            (is_trap ? (head_trap ? p.tval : s.sys_tval) : 0), "trap tval");
      const bool commit = ack && p.reg_we && ((p.rd & 31) != 0 || p.is_fp);
      check(Word(d.commit_valid_o, lane) == unsigned(commit), "namespace commit eligibility");
      check(bool(d.commit_accepted_o[lane]) == commit, "rename commit accepted");
      if (commit) {
        check(Word(d.commit_rd_o, lane) == (p.rd & 31), "commit rd");
        check(Word(d.commit_tag_o, lane) == e->tag, "commit tag");
        check(Word(d.commit_gen_o, lane) == Mask(e->gen, tag_bits), "commit generation");
      }
      const bool missing = valid && ready && !p.valid &&
          (lane == 0 ? !s.flush && !head_trap : bool(req_mask & (1u << (lane - 1))));
      check(Word(d.o_pay_missing_o, lane) == unsigned(missing), "payload missing");
      check(Word(d.o_exc_queued_o, lane) == unsigned(e && e->exc && lane != 0), "queued exception");
      const bool known_csr = p.csr_addr == kMcycle || p.csr_addr == kMinstret || p.csr_addr == kMscratch;
      check(Word(d.o_csr_unsupported_o, lane) == unsigned(ack && p.csr_we && !known_csr), "unsupported CSR");
    }
    const unsigned retired_now = PopCount(ack_mask);
    const unsigned event_count = retired_now + unsigned(trap);
    last_events = ack_mask | unsigned(trap);
    last_traps = unsigned(trap);
    check(d.o_event_count_o == event_count, "event count");
    check(!d.o_order_fault_o, "in-order ack fault");
    check(bool(d.trap_flush_o) == trap && bool(d.trap_valid_o) == trap, "trap flush");
    check(d.trap_pc_o == (trap && !queue.empty() ? queue.front().pc : 0), "trap PC");
    bool x0 = false;
    for (unsigned lane = 0; lane < width; ++lane)
      x0 |= (ack_mask & (1u << lane)) && s.pay[lane].reg_we && !s.pay[lane].is_fp && (s.pay[lane].rd & 31) == 0;
    check(bool(d.o_x0_retired_o) == x0, "integer x0 only");
    uint64_t csr_value = 0;
    const bool csr_supported = s.csr_addr == kMcycle || s.csr_addr == kMinstret || s.csr_addr == kMscratch;
    if (s.csr_read) csr_value = s.csr_addr == kMcycle ? mcycle : s.csr_addr == kMinstret ? minstret : s.csr_addr == kMscratch ? scratch : 0;
    check(d.csr_rd_data_o == csr_value, "pre-edge CSR read");
    check(bool(d.csr_rd_unsupported_o) == (s.csr_read && !csr_supported), "CSR read unsupported");
    const bool take = s.alloc && !buffer_flush && queue.size() < entries && s.num_uops >= 1 && s.num_uops <= max_uops;
    check(bool(d.rob_alloc_ok_o) == take, "ROB allocation accepted");
    check(d.rob_alloc_index_o == next_slot, "contiguous allocation index");
    check(d.rob_alloc_gen_o == Mask(generation, gen_bits), "monotonic allocation generation");
    if (s.complete && !buffer_flush) {
      Entry* target = Find(s.index, s.gen);
      const bool in_range = target && s.uop < target->num_uops;
      const bool duplicate = in_range && (target->done & (1u << s.uop));
      check(bool(d.rob_cmp_accepted_o) == (in_range && !duplicate), "completion accepted");
      check(bool(d.rob_cmp_duplicate_o) == duplicate, "duplicate completion");
      check(bool(d.rob_cmp_stale_o) == (target == nullptr), "stale completion generation");
    }
    seq += event_count; minstret += event_count; ++mcycle;
    for (unsigned lane = 0; lane < width; ++lane) {
      if (!(ack_mask & (1u << lane))) continue;
      const auto& p = s.pay[lane]; const auto& e = queue[lane];
      if (p.reg_we && ((p.rd & 31) != 0 || p.is_fp)) {
        cmt_tag[p.is_fp][p.rd & 31] = e.tag;
        cmt_gen[p.is_fp][p.rd & 31] = Mask(e.gen, tag_bits);
      }
      if (p.csr_we) {
        if (p.csr_addr == kMcycle) mcycle = p.csr_value;
        if (p.csr_addr == kMinstret) minstret = p.csr_value;
        if (p.csr_addr == kMscratch) scratch = p.csr_value;
      }
    }
    if (buffer_flush) { squashed += queue.size(); queue.clear(); }
    else {
      if (s.complete) {
        Entry* e = Find(s.index, s.gen);
        if (e && s.uop < e->num_uops && !(e->done & (1u << s.uop))) {
          e->done |= 1u << s.uop;
          e->exc |= s.cmp_exc;
        }
      }
      if (s.close) { Entry* e = Find(s.index, s.gen); if (e) e->closed = true; }
      for (unsigned lane = 0; lane < retired_now; ++lane) queue.pop_front();
      retired += retired_now;
      if (take) {
        queue.push_back({next_slot, Mask(generation, gen_bits), Mask(s.tag, tag_bits), s.num_uops, 0, s.pc, s.alloc_exc, !s.alloc_open});
        next_slot = (next_slot + 1) % entries; ++generation; ++allocated;
      }
    }
    d.clk = 1; d.eval(); clk.Tick(); d.clk = 0; d.eval();
    check(d.rob_occupied_o == queue.size(), "ROB occupancy");
    check(d.rob_alloc_total_o == allocated && d.rob_retired_total_o == retired && d.rob_squashed_total_o == squashed,
          "ROB conservation counters");
    check(allocated == retired + squashed + queue.size(), "allocation conservation");
    check(d.o_retire_seq_o == seq && d.o_minstret_o == minstret && d.o_mcycle_o == mcycle && d.o_mscratch_o == scratch,
          "architectural counters/CSR after edge");
    for (unsigned a = 0; a < 32; ++a) {
      check(Word(d.o_cmt_tag_o, a) == cmt_tag[0][a] && Word(d.o_cmt_gen_o, a) == cmt_gen[0][a], "integer committed map");
      check(Word(d.o_cmt_tag_fp_o, a) == cmt_tag[1][a] && Word(d.o_cmt_gen_fp_o, a) == cmt_gen[1][a], "FP committed map");
      check(Word(d.o_spec_tag_o, a) == a && Word(d.o_spec_gen_o, a) == 0, "retire leaves speculative map unchanged");
    }
    total_events += event_count;
    if (retired_now == width) ++full_width_cycles;
  }
  unsigned width = 0, entries = 0, max_uops = 0;
  uint32_t last_events = 0, last_traps = 0;
  uint64_t comparisons = 0, total_events = 0, full_width_cycles = 0;
  std::string phase;
  const std::deque<Entry>& Queue() const { return queue; }
 private:
  static unsigned PopCount(unsigned bits) { unsigned n = 0; for (; bits; bits &= bits - 1) ++n; return n; }
  uint32_t ExpectedMask(unsigned n) const { return n >= 32 ? ~0u : (1u << n) - 1; }
  Entry* Find(uint32_t slot, uint32_t gen) {
    for (auto& e : queue) if (e.slot == slot && e.gen == gen) return &e;
    return nullptr;
  }
  void Drive(const Stim& s) {
    d.alloc_valid_i = s.alloc; d.alloc_tag_i = s.tag; d.alloc_num_uops_i = s.num_uops;
    d.alloc_pc_i = s.pc; d.alloc_exc_i = s.alloc_exc; d.alloc_open_i = s.alloc_open;
    d.close_valid_i = s.close; d.close_index_i = s.index; d.close_gen_i = s.gen;
    d.cmp_valid_i = s.complete; d.cmp_index_i = s.index; d.cmp_gen_i = s.gen;
    d.cmp_uop_i = s.uop; d.cmp_exc_i = s.cmp_exc;
    d.obs_index_i = 0; d.rob_flush_i = s.rob_flush; d.flush_valid_i = s.flush;
    d.sys_trap_valid_i = s.sys_trap; d.sys_trap_cause_i = s.sys_cause; d.sys_trap_tval_i = s.sys_tval;
    d.csr_rd_valid_i = s.csr_read; d.csr_rd_addr_i = s.csr_addr;
    d.pay_valid_i = d.pay_reg_we_i = d.pay_is_fp_i = d.pay_csr_we_i = d.pay_is_store_i = 0;
    for (unsigned lane = 0; lane < width; ++lane) {
      const auto& p = s.pay[lane];
      d.pay_valid_i |= unsigned(p.valid) << lane; d.pay_reg_we_i |= unsigned(p.reg_we) << lane;
      d.pay_is_fp_i |= unsigned(p.is_fp) << lane; d.pay_csr_we_i |= unsigned(p.csr_we) << lane;
      d.pay_is_store_i |= unsigned(p.store) << lane;
      SetWord(d.pay_rd_i, lane, p.rd); SetWord(d.pay_csr_addr_i, lane, p.csr_addr);
      SetWord(d.pay_store_size_i, lane, p.size);
      SetDoubleWord(d.pay_value_i, lane, p.value); SetDoubleWord(d.pay_csr_value_i, lane, p.csr_value);
      SetDoubleWord(d.pay_store_addr_i, lane, p.addr); SetDoubleWord(d.pay_store_data_i, lane, p.data);
      SetDoubleWord(d.pay_exc_cause_i, lane, p.cause); SetDoubleWord(d.pay_exc_tval_i, lane, p.tval);
    }
  }
  Vmosaic_retire_tb& d; mosaic::ClockDriver& clk; uint64_t limit_;
  unsigned index_bits = 0, gen_bits = 0, tag_bits = 0, seq_bits = 0;
  std::deque<Entry> queue;
  uint32_t next_slot = 0, generation = 0, allocated = 0, retired = 0, squashed = 0;
  uint64_t seq = 0, minstret = 0, mcycle = 0, scratch = 0;
  std::array<std::array<uint32_t, 32>, 2> cmt_tag{}, cmt_gen{};
};

void HeadPrefix(Harness& h) {
  h.phase = "head-block-and-ready-prefix"; h.Fresh();
  std::vector<Entry> group;
  group.reserve(h.width);
  group.push_back(h.Alloc(40, h.max_uops > 1 ? 2 : 1));
  for (unsigned lane = 1; lane < h.width; ++lane) group.push_back(h.Alloc(40 + lane));
  for (unsigned lane = 1; lane < h.width; ++lane) h.Complete(group[lane]);
  for (unsigned delay = 0; delay < 48; ++delay) {
    h.Cycle(h.Payloads()); Require(h.last_events == 0, "completed younger entries passed delayed head");
  }
  h.Complete(group[0], group[0].num_uops - 1);
  if (group[0].num_uops > 1) {
    h.Cycle(h.Payloads()); Require(h.last_events == 0, "head retired on one of multiple children");
    h.Complete(group[0], 0);
  }
  h.Cycle(h.Payloads());
  Require(h.last_events == (1u << h.width) - 1, "completed prefix did not retire full width on one edge");
  Require(h.Queue().empty(), "full ready prefix left entries behind");

  h.phase = "closed-and-payload-boundaries"; h.Fresh();
  const Entry open = h.Alloc(44, 1, true); h.Complete(open);
  if (h.width > 1) { auto younger = h.Alloc(45); h.Complete(younger); }
  h.Cycle(h.Payloads()); Require(h.last_events == 0, "open head retired");
  h.Close(open);
  auto payload = h.Payloads(); payload.pay[0].valid = false;
  h.Cycle(payload); Require(h.last_events == 0, "younger payload passed missing head payload");
  h.Cycle(h.Payloads());
}
void NamespaceAndOrder(Harness& h) {
  h.phase = "committed-once-and-namespace-order"; h.Fresh();
  for (unsigned lane = 0; lane < h.width; ++lane) { auto e = h.Alloc(50 + lane); h.Complete(e); }
  h.Cycle(h.Payloads(true)); h.Cycle(Stim{});
  // f0 is a real FP destination; integer x0 never commits. Repeated FP writes
  // and same-number integer writes remain separate and resolve oldest-first.
  for (unsigned lane = 0; lane < h.width; ++lane) { auto e = h.Alloc(60 + lane); h.Complete(e); }
  auto s = h.Payloads();
  for (unsigned lane = 0; lane < h.width; ++lane) { s.pay[lane].rd = 0; s.pay[lane].is_fp = lane % 2 == 0; }
  h.Cycle(s);
  for (unsigned lane = 0; lane < h.width; ++lane) { auto e = h.Alloc(70 + lane); h.Complete(e); }
  s = h.Payloads(true);
  for (unsigned lane = 0; lane < h.width; ++lane) s.pay[lane].is_fp = lane % 2 == 0;
  h.Cycle(s);
}
void CsrBoundary(Harness& h) {
  h.phase = "csr-at-retire-and-head-alone"; h.Fresh();
  auto head = h.Alloc(80);
  for (unsigned lane = 1; lane < h.width; ++lane) { auto e = h.Alloc(80 + lane); h.Complete(e); }
  auto s = h.Payloads(); s.pay[0].csr_we = true; s.pay[0].csr_addr = kMscratch; s.pay[0].csr_value = 0x123456789abcdef0ull;
  h.Cycle(s); Require(h.last_events == 0, "CSR applied before execution completed");
  h.Complete(head); h.Cycle(s); Require(h.last_events == 1, "CSR head did not retire alone");
  h.Cycle(h.Payloads());
  auto read = Stim{}; read.csr_read = true; read.csr_addr = kMscratch; h.Cycle(read);
  if (h.width > 1) {
    for (unsigned lane = 0; lane < h.width; ++lane) { auto e = h.Alloc(90 + lane); h.Complete(e); }
    s = h.Payloads(); s.pay[1].csr_we = true; s.pay[1].csr_addr = kMcycle; s.pay[1].csr_value = 700;
    h.Cycle(s); Require(h.last_events == 1, "younger CSR did not stop ready prefix");
    s = h.Payloads(); s.pay[0].csr_we = true; s.pay[0].csr_addr = kMcycle; s.pay[0].csr_value = 700;
    h.Cycle(s); Require(h.last_events == 1, "CSR became head but did not retire alone");
    h.Cycle(h.Payloads());
  }
  for (uint32_t address : {kMinstret, uint32_t(0x777)}) {
    auto e = h.Alloc(93); h.Complete(e); s = h.Payloads();
    s.pay[0].csr_we = true; s.pay[0].csr_addr = address; s.pay[0].csr_value = 123;
    h.Cycle(s); read.csr_addr = address; h.Cycle(read);
  }
}
void TrapFlushAndGeneration(Harness& h) {
  h.phase = "trap-and-flush"; h.Fresh();
  auto fault = h.Alloc(100);
  for (unsigned lane = 1; lane < h.width; ++lane) { auto e = h.Alloc(100 + lane); h.Complete(e); }
  h.Complete(fault, 0, true);
  auto s = h.Payloads(); s.pay[0].cause = 2; s.pay[0].tval = 0xdeadbeef;
  s.pay[0].csr_we = true; s.pay[0].csr_addr = kMscratch; s.pay[0].csr_value = 555;
  s.pay[0].store = true; s.pay[0].addr = 0x90000000; s.pay[0].data = 0x55; s.pay[0].size = 3;
  h.Cycle(s); Require(h.last_events == 1 && h.last_traps == 1, "trap is not one lane0 event");
  Require(h.Queue().empty(), "trap did not flush younger ready entries");
  auto system = h.Alloc(110); h.Complete(system);
  s = h.Payloads(); s.sys_trap = true; s.sys_cause = 11; s.sys_tval = 0x1234;
  h.Cycle(s); Require(h.last_events == 1 && h.last_traps == 1, "system trap omitted architectural event");
  auto stale = h.Alloc(111); h.Complete(stale);
  s = h.Payloads(); s.flush = true; h.Cycle(s);
  Require(h.last_events == 0 && h.Queue().empty(), "recovery flush retired an entry");
  auto replacement = h.Alloc(112); h.Complete(stale); h.Complete(replacement); h.Cycle(h.Payloads());
  // Recycle every slot across multiple counter wraps. The model derives each
  // generation from accepted allocations, never from a DUT-returned identity.
  for (unsigned n = 0; n < h.entries * 5; ++n) {
    auto e = h.Alloc(40 + n % 50); h.Complete(e); h.Cycle(h.Payloads());
    if (n % 11 == 0) { auto dead = h.Alloc(99); Stim flush; flush.rob_flush = true; h.Cycle(flush); h.Complete(dead); }
  }
}
void Soak(Harness& h, uint64_t seed) {
  h.phase = "in-order-soak"; h.Fresh(); mosaic::Rng rng(seed);
  for (unsigned cycle = 0; cycle < 4000; ++cycle) {
    Stim s = h.Payloads();
    const uint64_t r = rng.Next();
    for (unsigned lane = 0; lane < h.width; ++lane) {
      s.pay[lane].valid &= ((r >> lane) & 3) != 0;
      s.pay[lane].is_fp = (r >> (lane + 8)) & 1;
      s.pay[lane].rd = (r >> (lane + 12)) & 31;
      s.pay[lane].store = (r >> (lane + 20)) & 1;
      s.pay[lane].addr = 0x90000000 + cycle * 8; s.pay[lane].data = r; s.pay[lane].size = 3;
    }
    if (!h.Queue().empty()) {
      const auto& e = h.Queue()[r % h.Queue().size()];
      s.complete = true; s.index = e.slot; s.gen = e.gen; s.uop = (r >> 16) % e.num_uops;
      s.close = (r & 7) == 0; s.cmp_exc = (r & 511) == 17;
    }
    if (h.Queue().size() < h.entries && (r & 3) != 0) {
      s.alloc = true; s.tag = 32 + (r % 80); s.num_uops = 1 + (r % (h.max_uops > 2 ? 2 : h.max_uops));
      s.pc = 0x80000000 + cycle * 4; s.alloc_open = (r & 15) == 2;
    }
    s.flush = (r & 127) == 12;
    h.Cycle(s);
  }
}
} // namespace
int main(int argc, char** argv) {
  mosaic::Options options; std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str()); return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clock; Vmosaic_retire_tb dut;
  bool passed = true; std::string detail;
  try {
    Harness h(dut, clock, options.max_cycles);
    HeadPrefix(h); NamespaceAndOrder(h); CsrBoundary(h); TrapFlushAndGeneration(h); Soak(h, options.seed);
    detail = "retire contract holds: " + std::to_string(h.comparisons) + " shadow comparisons over " +
        std::to_string(clock.cycle()) + " cycles; " + std::to_string(h.total_events) + " events; " +
        std::to_string(h.full_width_cycles) + " full-width cycles at width " + std::to_string(h.width);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "contract holds", "contract violated"); passed = false; detail = f.what;
  }
  dut.final(); reporter.Check(passed, "no contract violation in any phase");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
