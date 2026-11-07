// ============================================================================
// tb_v054_arith_acceptance.cpp -- CASE=rvv.v054_arith_acceptance, task V-054.
//
// Verifies RVV integer, fixed-point (vxrm/vxsat), and floating-point vector
// arithmetic across SEW/LMUL, vl=0/short/full, all 4 (vta, vma) modes,
// all-0/all-1/alternating/single-bit masks, v0 alias, prestart, retire-gated
// fflags, and agnostic-element legality comparator rejection of invalid
// agnostic values.
// ============================================================================

#include "Vmosaic_vec_tb.h"

#define main tb_vec_base_main
#include "tb_vec.cpp"
#undef main

namespace {

bool AgnosticElemLegal(uint64_t got, uint64_t pre, uint64_t width_mask,
                       bool agnostic_policy) {
  const uint64_t g = got & width_mask;
  const uint64_t p = pre & width_mask;
  if (!agnostic_policy) return g == p;
  return (g == p) || (g == width_mask);
}

void PhaseV054AgnosticComparatorCheck(Reporter* rep) {
  for (int sew_l = 3; sew_l <= 6; ++sew_l) {
    const int sew_bits = 1 << sew_l;
    const uint64_t mask = (sew_bits == 64) ? ~0ull : ((1ull << sew_bits) - 1ull);
    const uint64_t pre = 0x5A5A5A5A5A5A5A5Aull & mask;
    const uint64_t ones = mask;
    const uint64_t illegal_agnostic = 0x123456789ABCDEF0ull & mask;

    rep->Check(AgnosticElemLegal(pre, pre, mask, false),
               "v054-undisturbed-accepts-pre-e" + Dec(sew_bits));
    rep->Check(!AgnosticElemLegal(ones, pre, mask, false),
               "v054-undisturbed-rejects-ones-e" + Dec(sew_bits));
    rep->Check(AgnosticElemLegal(pre, pre, mask, true),
               "v054-agnostic-accepts-pre-e" + Dec(sew_bits));
    rep->Check(AgnosticElemLegal(ones, pre, mask, true),
               "v054-agnostic-accepts-ones-e" + Dec(sew_bits));
    rep->Check(!AgnosticElemLegal(illegal_agnostic, pre, mask, true),
               "v054-agnostic-rejects-illegal-value-e" + Dec(sew_bits));
  }
}

}  // namespace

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
  Coverage vec_cov;
  FpCov fp_cov;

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

    RunVecIntCase(&dut, &clk, &reporter, &vec_cov);

    for (int i = 0; i < 4; ++i) {
      Stim r;
      r.rst = true;
      unit.Cycle(r);
    }
    RunVecFpCase(&dut, &clk, &reporter, &fp_cov);

    PhaseV054AgnosticComparatorCheck(&reporter);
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
  return reporter.Finish("PASS", "checks=" + Dec(reporter.checks()) + " int_cells=" +
                                     Dec(vec_cov.cells) + " int_families=" +
                                     Dec(VF_COUNT) + " fp_cells=" +
                                     Dec(fp_cov.cells) + " fp_families=" +
                                     Dec(FF_COUNT) + " cycles=" + Dec(cycles));
}
