// ============================================================================
// tb_v055_permute_reduce.cpp -- CASE=rvv.v055_permute_reduce_acceptance,
// task V-055.
//
// Verifies cross-lane permutations (vslideup/down/1up/1down, vrgather,
// vcompress), mask generation (vmand..vmxnor, vcpop, vfirst, vmsbf/vmsif/vmsof,
// viota, vid), integer and floating-point reductions (ordered vfredosum vs
// unordered vfredusum), widening/narrowing EEW/EMUL, and register-overlap
// legality rules.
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
  Coverage vec_cov;
  FpCov fp_cov;

  std::string detail;
  bool aborted = false;
  try {
    auto reset4 = [&]() {
      for (int i = 0; i < 4; ++i) {
        Stim r;
        r.rst = true;
        unit.Cycle(r);
      }
    };
    reset4();
    const uint32_t rob_w = dut.o_rob_index_w;
    const uint32_t gen_w = dut.o_rob_gen_w;
    const uint32_t uop_w = dut.o_uop_index_w;
    if (rob_w == 0 || rob_w > 32 || gen_w == 0 || gen_w > 32 || uop_w == 0 || uop_w > 32) {
      reporter.Check(false, "geometry: the DUT reported an unusable identity width");
      return reporter.Finish("FAIL", "geometry");
    }
    unit.Masks((1ull << rob_w) - 1ull, (1ull << gen_w) - 1ull, (1ull << uop_w) - 1ull);

    int reason_hist[RSN_COUNT] = {0};
    bool class_seen[VOP_COUNT] = {false};
    PhaseGeometry(&unit, &reporter);
    PhaseVtypeMatrix(&unit, &reporter, reason_hist);
    PhaseOpMatrix(&unit, &reporter, reason_hist, class_seen);
    PhaseLaneInvariance(&unit, &reporter);
    PhaseReasonCoverage(&unit, &reporter, reason_hist, class_seen);
    PhaseDescriptorProgress(&unit, &reporter);
    PhaseFaultProgress(&unit, &reporter);
    PhaseResetInFlight(&unit, &reporter);

    reset4();
    RunVecIntCase(&dut, &clk, &reporter, &vec_cov);

    reset4();
    RunMaskPrefixSemanticsCase(&dut, &clk, &reporter);

    reset4();
    RunMaskPrefixMaskedCase(&dut, &clk, &reporter);

    reset4();
    RunVecFpCase(&dut, &clk, &reporter, &fp_cov);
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
                                     Dec(vec_cov.cells) + " fp_cells=" +
                                     Dec(fp_cov.cells) + " mask_prefix_ops=3 cycles=" +
                                     Dec(cycles));
}
