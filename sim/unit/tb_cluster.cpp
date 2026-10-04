// Consumer-visible configured ALU execution, result stalls, fairness and purge.
#include "mosaic_platform.h"
#include "sim_common.h"
#include "Vmosaic_cluster_tb.h"
#include "verilated.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace {
constexpr uint32_t Id(unsigned rob, unsigned gen, unsigned child) {
  return (rob << 10) | (gen << 3) | child;
}
struct Expected {
  uint64_t value;
  unsigned tag;
  unsigned gen;
  bool value_valid = true;
};
struct Packet {
  uint32_t id;
  uint64_t value;
  unsigned tag, gen, hart;
  bool value_valid, x0, exc;
  bool operator==(const Packet& b) const {
    return id == b.id && value == b.value && tag == b.tag && gen == b.gen &&
           hart == b.hart && value_valid == b.value_valid && x0 == b.x0 && exc == b.exc;
  }
};
class Bench {
 public:
  Bench(Vmosaic_cluster_tb& dut, mosaic::Reporter& reporter, uint64_t limit)
      : d(dut), rep(reporter), limit_(limit) {}
  Packet Read() const {
    return Packet{d.wb_uop, d.wb_value, d.wb_dst_tag, d.wb_dst_gen, d.wb_hart,
                  d.wb_value_valid != 0, d.wb_x0 != 0, d.wb_exc != 0};
  }
  void Settle() { d.clk = 0; d.eval(); }
  void Step() {
    Settle();
    if (cycles >= limit_) {
      rep.Check(false, "cluster: explicit scenario fits cycle limit");
      return;
    }
    for (unsigned lane = 0; lane < d.physical_alus; ++lane) {
      if ((d.exec_mask & (1u << lane)) == 0) continue;
      const uint32_t id = d.exec_uop[lane];
      rep.Check(executed.insert(id).second,
                "cluster: each ALU uop executes once across unique grant lanes");
      auto it = owed.find(id);
      rep.Check(it != owed.end() && it->second.value == d.exec_value[lane],
                "cluster: executing physical ALU computes its own correct result");
    }
    const bool take = d.wb_valid && d.wb_ready;
    Packet p{};
    if (take) {
      p = Read();
      auto it = owed.find(p.id);
      rep.Check(it != owed.end(), "cluster: WB consumer receives no duplicate or purged identity");
      if (it != owed.end()) {
        const Expected& e = it->second;
        rep.Check(p.value == e.value && p.tag == e.tag && p.gen == e.gen && p.hart == 1 &&
                      p.value_valid == e.value_valid && p.x0 == (e.tag == 0) && !p.exc,
                  "cluster: distinct completion retains value, hart, ROB/uop and PRF generations");
        owed.erase(it);
      }
      received.insert(p.id);
      received_order.push_back(p.id);
    }
    d.clk = 1; d.eval(); d.clk = 0; d.eval(); ++cycles;
    // Model the real durable wakeup seen after a consumed WB packet. This is
    // not execution feedback: blocked dependents wait until their exact tag/gen.
    d.wu_valid = take && p.value_valid;
    if (d.wu_valid) { d.wu_tag = p.tag; d.wu_gen = p.gen; d.wu_val = p.value; }
  }
  void Reset() {
    d.ins_valid = 0; d.wu_valid = 0; d.flush = 0; d.wb_ready = 0;
    d.redir_ack = 0; d.md_ready = 0; d.fp_ready = 0; d.fab_dyn = 0;
    d.ins_is_jal = 0; d.ins_is_jalr = 0; d.ins_writes_link = 0;
    d.ins_class = 0; d.ins_pc = 0x80000000; d.ins_imm = 0; d.ins_br_funct = 0;
    d.rst = 1;
    for (int i = 0; i < 4; ++i) Step();
    d.rst = 0; Settle(); owed.clear(); executed.clear(); received.clear();
    received_order.clear();
  }
  void Insert(unsigned rob, unsigned child, unsigned op, unsigned source_tag,
              unsigned source_gen, unsigned dst, uint64_t b, uint64_t result) {
    d.ins_valid = 1; d.ins_uop = Id(rob, 17, child); d.ins_class = 0; d.ins_alu_op = op;
    d.ins_src1_tag = source_tag; d.ins_src1_gen = source_gen;
    d.ins_src1_ready = 0; d.ins_src1_val = 0xdeadbeef;
    d.ins_src2_tag = 0; d.ins_src2_gen = 0; d.ins_src2_ready = 1; d.ins_src2_val = b;
    d.ins_dst_tag = dst; d.ins_dst_gen = 9;
    owed.emplace(d.ins_uop, Expected{result, dst, 9});
    Settle(); rep.Check(d.ins_ready, "cluster: directed queue insertion accepted");
    Step(); d.ins_valid = 0;
  }
  Vmosaic_cluster_tb& d;
  mosaic::Reporter& rep;
  std::map<uint32_t, Expected> owed;
  std::set<uint32_t> executed, received;
  std::vector<uint32_t> received_order;
  uint64_t cycles = 0;
 private:
  uint64_t limit_;
};

void ParallelAndStall(Bench& b) {
  auto& d = b.d;
  const unsigned n = d.physical_alus;
  const unsigned entries = n;
  // Every independent source is blocked until the same durable wakeup; unlike
  // single-port dispatch this builds enough queued candidates for one edge.
  for (unsigned i = 0; i < entries; ++i) {
    const unsigned op = i % 2 == 0 ? 0 : 5;
    const uint64_t rhs = 7 + i;
    b.Insert(10 + i, i & 7, op, 10, 6, 40 + i, rhs,
             op == 0 ? 100 + rhs : 100 ^ rhs);
  }
  d.wu_valid = 1; d.wu_tag = 10; d.wu_gen = 5; d.wu_val = 999; b.Settle();
  b.rep.Check(d.exec_mask == 0, "cluster: stale wakeup cannot execute blocked ALUs");
  b.Step();
  d.wu_valid = 1; d.wu_tag = 10; d.wu_gen = 6; d.wu_val = 100; b.Settle();
  b.rep.Check(d.exec_mask == ((1u << n) - 1u),
              "cluster.parallel_same_edge: every configured ALU accepts an independent queued uop");
  if (n == 2) {
    b.rep.Check(d.exec_uop[0] == Id(10, 17, 0) && d.exec_uop[1] == Id(11, 17, 1) &&
                    d.exec_value[0] == 107 && d.exec_value[1] == (100 ^ 8),
                "cluster.parallel_same_edge: two physical datapaths compute distinct correct values");
  }
  b.Step(); b.Settle();
  // The first batch fits even when ALU count equals IQ depth. Enqueue refill
  // and dependent consumers only after that batch executes and frees IQ slots.
  b.Insert(10 + n, n & 7, 0, 40, 9, 40 + n, 11, 118);
  b.Insert(11 + n, 5, 0, 40, 9, 41 + n, 33, 140);
  b.rep.Check(d.wb_valid, "cluster: simultaneous execution offers a completed result");
  const Packet held = b.Read();
  for (int i = 0; i < 5; ++i) {
    b.rep.Check(d.wb_valid && b.Read() == held,
                "cluster: WB stall holds the entire selected completion packet");
    b.Step(); b.Settle();
  }
  for (unsigned cycle = 0; cycle < 80 && !b.owed.empty(); ++cycle) {
    d.wb_ready = cycle % 4 != 1;
    b.Step();
  }
  b.rep.Check(b.owed.empty() && b.received.size() == entries + 2,
              "cluster.parallel_completion_lossless: every simultaneous and dependent result is consumed once");
  if (n >= 2) {
    const auto first = std::find(b.received_order.begin(), b.received_order.end(), Id(10, 17, 0));
    const auto extra = std::find(b.received_order.begin(), b.received_order.end(), Id(11, 17, 1));
    const auto refill = std::find(b.received_order.begin(), b.received_order.end(), Id(10 + n, 17, n & 7));
    b.rep.Check(first < refill && extra < refill,
                "cluster: old completed lanes drain before dependent refill traffic");
  }
}

void PurgeAndBranch(Bench& b) {
  auto& d = b.d;
  b.Reset();
  const unsigned n = d.physical_alus;
  for (unsigned i = 0; i < n; ++i) b.Insert(30 + i, i, 0, 12, 7, 60 + i, 1 + i, 201 + i);
  d.wu_valid = 1; d.wu_tag = 12; d.wu_gen = 7; d.wu_val = 200;
  b.Step(); b.Settle();
  b.Insert(30 + n, 3, 0, 13, 7, 60 + n, 1, 1);
  b.rep.Check(d.wb_valid, "cluster: purge starts with stalled completed results");
  b.owed.clear();
  d.flush = 1; d.ins_valid = 1; d.ins_src1_ready = 1;
  b.Settle();
  b.rep.Check(!d.wb_valid && d.exec_mask == 0 && !d.ins_ready,
              "cluster: flush cancels completions and execution on its assertion edge");
  b.Step(); d.flush = 0; d.ins_valid = 0; d.wb_ready = 1;
  // Each named kill removes at least one entry and restarts a bounded scan.
  constexpr unsigned purge_bound =
      (MOSAIC_CFG_IQ_ENTRIES + 1) * (MOSAIC_CFG_IQ_ENTRIES + 2);
  for (unsigned i = 0; i < purge_bound; ++i) {
    b.Step();
    if (!d.flush_busy) break;
  }
  b.rep.Check(!d.flush_busy && d.count == 0 && !d.wb_valid && b.received.empty(),
              "cluster: purge kills blocked entries and every stalled per-lane completion");
  b.Insert(50, 7, 1, 14, 4, 80, 9, 291);
  d.wu_valid = 1; d.wu_tag = 14; d.wu_gen = 4; d.wu_val = 300;
  for (unsigned i = 0; i < 20 && !b.owed.empty(); ++i) b.Step();
  b.rep.Check(b.owed.empty() && b.received.count(Id(50, 17, 7)) == 1,
              "cluster: post-purge reuse executes a fresh identity without stale WB");

  // A held branch resolution still owns its single request slot while ALUs in
  // other lanes may execute. Acknowledgement, not WB, frees that request.
  d.ins_valid = 1; d.ins_uop = Id(55, 18, 6); d.ins_class = 1;
  d.ins_pc = 0x80001000; d.ins_imm = 16; d.ins_br_funct = 0;
  d.ins_src1_ready = 1; d.ins_src2_ready = 1;
  d.ins_src1_val = 5; d.ins_src2_val = 5; d.ins_dst_tag = 0;
  b.owed.emplace(d.ins_uop, Expected{0x80001004, 0, 9, false});
  b.Step(); d.ins_valid = 0; b.Settle();
  b.rep.Check(d.redir_valid && d.redir_taken && d.redir_pc == 0x80001010 &&
                  d.redir_rob_index == 55 && d.redir_rob_gen == 18,
              "cluster: branch request retains taken target and exact macro identity");
  for (int i = 0; i < 3; ++i) {
    b.Step();
    b.rep.Check(d.redir_valid && d.redir_rob_index == 55,
                "cluster: branch resolution remains held until named arbiter acknowledgement");
  }
  d.redir_ack = 1; b.Step(); d.redir_ack = 0; b.Settle();
  b.rep.Check(!d.redir_valid && b.owed.empty(),
              "cluster: branch acknowledgement clears request independently of completion consumption");
}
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
  Vmosaic_cluster_tb dut;
  Bench bench(dut, rep, opt.max_cycles);
  bench.Reset();
  ParallelAndStall(bench);
  PurgeAndBranch(bench);
  dut.final();
  return rep.Finish(rep.failures() ? "FAIL" : "PASS",
                    std::to_string(bench.cycles) + " cycles; configured ALUs=" +
                    std::to_string(dut.physical_alus) + "; accepted physical execution and WB consumer checks");
}
