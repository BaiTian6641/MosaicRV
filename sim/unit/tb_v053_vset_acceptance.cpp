// ============================================================================
// tb_v053_vset_acceptance.cpp -- CASE=rvv.v053_vset_acceptance, task V-053.
//
// Verifies vsetvli/vsetivli/vsetvl AVL boundaries (0, 1, VLMAX-1, VLMAX,
// VLMAX+1, 2*VLMAX-1, 2*VLMAX), rd/rs1 zero combinations, all 22 legal and 42
// illegal (SEW, LMUL) pairs, vill behavior, ratified RVV 1.0 vtype bit layout,
// vstart reset/preservation, and VS=Off trap behavior.
// ============================================================================

#include "Vmosaic_vec_tb.h"

#define main tb_vec_base_main
#include "tb_vec.cpp"
#undef main

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr,
                 "usage: %s --case <id> [--out <dir>] [--seed <n>] "
                 "[--max-cycles <n>] [--verbose]\n%s\n",
                 argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  ClockDriver clk;
  Vmosaic_vec_tb dut;
  Dut unit(&dut, &clk, &reporter);
  VsetCounts vset_counts;
  LayoutCounts layout_counts;

  std::string detail;
  bool aborted = false;
  try {
    for (int i = 0; i < 4; ++i) {
      Stim r;
      r.rst = true;
      unit.Cycle(r);
    }
    const uint32_t rob_w = dut.o_rob_index_w;
    const uint32_t gen_w = dut.o_rob_gen_w;
    const uint32_t uop_w = dut.o_uop_index_w;
    if (rob_w == 0 || rob_w > 32 || gen_w == 0 || gen_w > 32 || uop_w == 0 || uop_w > 32) {
      reporter.Check(false, "geometry: the DUT reported an unusable identity width");
      return reporter.Finish("FAIL", "geometry");
    }
    unit.Masks((1ull << rob_w) - 1ull, (1ull << gen_w) - 1ull, (1ull << uop_w) - 1ull);

    RunVsetCase(&dut, &unit, &clk, &reporter, &vset_counts);

    for (int i = 0; i < 4; ++i) {
      Stim r;
      r.rst = true;
      unit.Cycle(r);
    }
    RunVtypeLayoutCase(&dut, &unit, &clk, &reporter, &layout_counts);
  } catch (const std::exception& e) {
    aborted = true;
    detail = e.what();
  }

  const int cycles = static_cast<int>(clk.cycle());
  dut.final();
  if (aborted) {
    return reporter.Finish("FAIL", "aborted: " + detail);
  }
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL", "checks=" + Dec(reporter.checks()) + " cycles=" +
                                         Dec(cycles));
  }
  return reporter.Finish("PASS", "checks=" + Dec(reporter.checks()) + " vtypes=" +
                                     Dec(vset_counts.vtypes) + " avl_bands=" +
                                     Dec(vset_counts.avl_bands) + " words=" +
                                     Dec(layout_counts.words) + " descriptors=" +
                                     Dec(layout_counts.descriptors) + " cycles=" +
                                     Dec(cycles));
}
