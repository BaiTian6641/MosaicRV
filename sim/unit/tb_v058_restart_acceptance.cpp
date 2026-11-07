// sim/unit/tb_v058_restart_acceptance.cpp
//
// CASE=rvv.v058_restart_acceptance (task V-058).
//
// Partial-Completion Fault, vstart Restart, and Interrupt-Between-Elements Suite:
//   - Runs RunVecRestartCase (partial-fault prefix commit, suffix suppression,
//     fault-element reporting, and restart from vstart > 0 across unit, strided,
//     and indexed loads/stores, plus interrupt boundary stop and resume).
//   - Runs RunStopPathCase (in-flight response drain/discard across fault,
//     whole-register fault, speculative redirect, and interrupt boundary stop).
//   - Runs RunMaskPrefixVstartCase (non-restartable instructions trap illegal
//     when vstart != 0 while preserving vstart).

#include "Vmosaic_vec_tb.h"

#define main tb_vec_base_main
#include "tb_vec.cpp"
#undef main

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  if (options.case_id != "rvv.v058_restart_acceptance") {
    std::fprintf(stderr, "unexpected --case '%s' (expected rvv.v058_restart_acceptance)\n",
                 options.case_id.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  ClockDriver clk;
  Vmosaic_vec_tb dut;
  Dut unit(&dut, &clk, &reporter);
  RstCoverage rst_cov;
  StopCoverage stop_cov;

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
    unit.Masks((1ull << rob_w) - 1ull, (1ull << gen_w) - 1ull, (1ull << uop_w) - 1ull);

    RunVecRestartCase(&dut, &clk, &reporter, &rst_cov);
    RunStopPathCase(&dut, &clk, &reporter, &stop_cov);
    RunMaskPrefixVstartCase(&dut, &clk, &reporter);
  } catch (const std::exception& e) {
    aborted = true;
    detail = e.what();
  }

  const int cycles = static_cast<int>(clk.cycle());
  if (aborted) return reporter.Finish("FAIL", "aborted: " + detail);
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL", "checks=" + Dec(reporter.checks()) + " cycles=" + Dec(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + Dec(reporter.checks()) +
                             " rst_cells=" + Dec(rst_cov.cells) +
                             " intr_cells=" + Dec(rst_cov.intr_cells) +
                             " restart_cells=" + Dec(rst_cov.restart_cells) +
                             " stop_inflight=" + Dec(stop_cov.inflight_cells) +
                             " cycles=" + Dec(cycles));
}
