// CASE=rename.width_lanes.
//
// Drives the two `mosaic_rename` instances in
// sim/tb/mosaic_rename_width_tb.sv -- the same module at LANES=2 (the wider
// configuration) and LANES=1 -- and checks that the lane-count parameter
// genuinely selects the number of allocation lanes rather than being an ignored
// knob:
//
//   * a group of two real destinations allocates two distinct tags at LANES=2
//     and exactly one at LANES=1, where lane 1 is reported refused;
//   * lane 1's source ports read as x0 (inert) at LANES=1 and read the real
//     register at LANES=2;
//   * a group of one and an x0 write behave identically at both widths;
//   * the free count is the population count of the free mask at both widths;
//   * a checkpoint/squash restores the free count at both widths.
//
// The expected numbers are derived from the elaborated geometry the wrapper
// reads back (`o_entries`, `o_arch_regs`), not written as literals, so a profile
// change cannot silently narrow the check.

#include "sim_common.h"
#include "verilated.h"
#include "Vmosaic_rename_width_tb.h"

#include <cstdint>
#include <cstdio>
#include <string>

namespace {

constexpr int kResetCycles = 4;

struct Group {
  bool req = false;
  uint32_t rd = 0;
  bool req2 = false;
  uint32_t rd2 = 0;
  uint32_t rs1 = 0;
  uint32_t rs3 = 0;
  bool ckpt = false;
  bool squash = false;
};

class Bench {
 public:
  Bench(mosaic::Reporter& reporter, Vmosaic_rename_width_tb* top)
      : reporter_(reporter), top_(top) {}

  bool Resetting() const { return reset_remaining_ > 0; }
  void PulseReset(int cycles) { reset_remaining_ = cycles; }
  uint64_t cycles() const { return cycles_; }
  int checks() const { return checks_; }
  uint64_t failures() const { return failures_; }

  void Check(bool ok, const std::string& what) {
    ++checks_;
    if (!ok) ++failures_;
    reporter_.Check(ok, what);
    if (!ok && first_.empty()) first_ = what;
  }

  uint32_t PopWide(const VlWide<3>& mask, uint32_t width) {
    uint32_t n = 0;
    for (uint32_t b = 0; b < width; ++b) n += (mask[b / 32] >> (b % 32)) & 1u;
    return n;
  }

  bool WideNonzero(const VlWide<3>& mask) {
    return (mask[0] | mask[1] | mask[2]) != 0;
  }

  void Drive(const Group& g) {
    top_->w2_alloc_req = g.req;
    top_->w2_alloc_rd = g.rd;
    top_->w2_alloc2_req = g.req2;
    top_->w2_alloc2_rd = g.rd2;
    top_->w2_rs1_addr = g.rs1;
    top_->w2_rs3_addr = g.rs3;
    top_->w2_ckpt_valid = g.ckpt;
    top_->w2_squash = g.squash;

    top_->w1_alloc_req = g.req;
    top_->w1_alloc_rd = g.rd;
    top_->w1_alloc2_req = g.req2;
    top_->w1_alloc2_rd = g.rd2;
    top_->w1_rs1_addr = g.rs1;
    top_->w1_rs3_addr = g.rs3;
    top_->w1_ckpt_valid = g.ckpt;
    top_->w1_squash = g.squash;
  }

  // Present `g` combinationally and return the answers; the effect lands at the
  // rising edge the caller takes with Step().
  void Step(const Group& g) {
    const bool rst = Resetting();
    top_->rst = rst ? 1 : 0;
    Drive(g);

    top_->clk = 0;
    top_->eval();
    ObserveConservation(rst);

    top_->clk = 1;
    top_->eval();
    top_->clk = 0;
    top_->eval();
    ++cycles_;
    if (rst && reset_remaining_ > 0) --reset_remaining_;
  }

  // Combinational answers for the group currently on the wires.
  uint32_t FreeW2() const { return top_->w2_free_count; }
  uint32_t FreeW1() const { return top_->w1_free_count; }

  void ObserveConservation(bool rst) {
    if (rst) return;
    Check(FreeW2() == PopWide(top_->w2_dbg_free_mask, entries_),
          "w2: free_count equals the population count of the free mask");
    Check(FreeW1() == PopWide(top_->w1_dbg_free_mask, entries_),
          "w1: free_count equals the population count of the free mask");
  }

  void SetGeometry() {
    entries_ = top_->o_entries;
    arch_ = top_->o_arch_regs;
    base_ = entries_ - arch_;
  }

  uint32_t entries() const { return entries_; }
  uint32_t arch() const { return arch_; }
  uint32_t base() const { return base_; }
  const std::string& first_failure() const { return first_; }

 private:
  mosaic::Reporter& reporter_;
  Vmosaic_rename_width_tb* top_;
  uint32_t entries_ = 0;
  uint32_t arch_ = 0;
  uint32_t base_ = 0;
  uint64_t cycles_ = 0;
  int checks_ = 0;
  uint64_t failures_ = 0;
  int reset_remaining_ = kResetCycles;
  std::string first_;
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
  mosaic::Reporter rep(opt, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_rename_width_tb* top = new Vmosaic_rename_width_tb;
  Bench bench(rep, top);

  // ---- reset --------------------------------------------------------------
  top->rst = 1;
  top->eval();
  bench.SetGeometry();
  for (int i = 0; i < kResetCycles; ++i) bench.Step(Group{});

  const uint32_t base = bench.base();
  bench.Check(top->w2_free_count == base,
              "w2: free count at reset is entries - architectural registers");
  bench.Check(top->w1_free_count == base,
              "w1: free count at reset is entries - architectural registers");
  bench.Check(bench.WideNonzero(top->w2_dbg_free_mask) &&
                  bench.WideNonzero(top->w1_dbg_free_mask),
              "both widths own the architectural reset mappings");

  // ---- a group of one is identical at both widths --------------------------
  Group one;
  one.req = true;
  one.rd = 5;
  bench.Step(one);
  bench.Check(top->w2_alloc_accepted && top->w2_alloc_new_valid && !top->w2_alloc_is_x0,
              "w2: a group of one is accepted and allocates");
  bench.Check(top->w1_alloc_accepted && top->w1_alloc_new_valid && !top->w1_alloc_is_x0,
              "w1: a group of one is accepted and allocates");
  bench.Check(top->w2_alloc_new_tag == top->w1_alloc_new_tag,
              "both widths take the same tag for a group of one");
  bench.Check(top->w2_free_count == base - 1 && top->w1_free_count == base - 1,
              "both widths drop the free count by one for a group of one");

  // ---- a group of two: two tags at LANES=2, one at LANES=1 ----------------
  Group two;
  two.req = true;
  two.rd = 6;
  two.req2 = true;
  two.rd2 = 7;
  bench.Step(two);
  bench.Check(top->w2_alloc_accepted && top->w2_alloc2_accepted &&
                  top->w2_alloc_new_valid && top->w2_alloc2_new_valid,
              "w2: a group of two real destinations is accepted whole");
  bench.Check(top->w2_alloc_new_tag != top->w2_alloc2_new_tag,
              "w2: the two lanes take distinct tags");
  bench.Check(top->w1_alloc_accepted && !top->w1_alloc2_accepted &&
                  !top->w1_alloc2_new_valid,
              "w1: the same request allocates one lane and reports lane 1 refused");
  bench.Check(top->w2_free_count == base - 3 && top->w1_free_count == base - 2,
              "w2 drops two tags for the group, w1 drops one");

  // ---- lane 1's sources are inert at LANES=1 ------------------------------
  Group src;
  src.rs1 = 5;
  src.rs3 = 7;
  src.req2 = true;
  src.rd2 = 9;
  bench.Step(src);
  bench.Check(top->w1_rs3_is_x0,
              "w1: lane 1's source is presented as x0 (inert)");
  bench.Check(!top->w2_rs3_is_x0,
              "w2: lane 1's source reads the real register");
  bench.Check(top->w1_rs3_ready && top->w1_rs3_tag == 0,
              "w1: lane 1's source is a ready zero identity");

  // ---- x0 writes allocate nothing at both widths --------------------------
  Group x0;
  x0.req = true;
  x0.rd = 0;
  const uint32_t before_w2 = top->w2_free_count;
  const uint32_t before_w1 = top->w1_free_count;
  bench.Step(x0);
  bench.Check(top->w2_alloc_accepted && top->w2_alloc_is_x0 && !top->w2_alloc_new_valid,
              "w2: a write to x0 is accepted and allocates nothing");
  bench.Check(top->w1_alloc_accepted && top->w1_alloc_is_x0 && !top->w1_alloc_new_valid,
              "w1: a write to x0 is accepted and allocates nothing");
  bench.Check(top->w2_free_count == before_w2 && top->w1_free_count == before_w1,
              "an x0 write does not move the free count at either width");

  // ---- checkpoint and squash restore the free count -----------------------
  // A branch checkpoint is restorable only at a committed boundary (`spec ==
  // cmt`), which the allocations above have left behind, so this phase starts
  // from a fresh reset: the checkpoint is taken at the reset boundary, then a
  // group allocates, then the squash must undo it exactly.
  bench.PulseReset(kResetCycles);
  while (bench.Resetting()) bench.Step(Group{});
  bench.Step(Group{});
  Group ckpt;
  ckpt.ckpt = true;
  bench.Step(ckpt);  // no allocation in the checkpoint cycle: a committed boundary
  const uint32_t w2_at_ckpt = top->w2_free_count;
  const uint32_t w1_at_ckpt = top->w1_free_count;
  Group alloc2;
  alloc2.req = true;
  alloc2.rd = 10;
  alloc2.req2 = true;
  alloc2.rd2 = 11;
  bench.Step(alloc2);
  bench.Check(top->w2_free_count == w2_at_ckpt - 2 && top->w1_free_count == w1_at_ckpt - 1,
              "after the group, each width holds its own allocation");
  Group squash;
  squash.squash = true;
  bench.Step(squash);
  bench.Check(top->w2_squash_accepted && top->w1_squash_accepted,
              "the squash is accepted at both widths");
  bench.Check(top->w2_free_count == w2_at_ckpt && top->w1_free_count == w1_at_ckpt,
              "the squash restores the free count at both widths");

  top->final();
  delete top;

  std::string detail = std::to_string(bench.checks()) + " checks over " +
                       std::to_string(bench.cycles()) + " cycles, " +
                       std::to_string(bench.entries()) + " entries";
  if (bench.failures() > 0) {
    return rep.Finish("FAIL", std::to_string(bench.failures()) + " of " +
                                  std::to_string(bench.checks()) + " checks failed: " +
                                  bench.first_failure());
  }
  return rep.Finish("PASS", detail);
}
