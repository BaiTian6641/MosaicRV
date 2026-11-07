// ============================================================================
// tb_stage5_personality.cpp — Hybrid Personality Controller (I-071, V-069)
//
// Exercises `mosaic_personality_ctrl`:
//   - Slow-timescale PMU phase transitions (`SCALAR`, `SMT`, `BORROW`, `RVV`,
//     `COHORT`)
//   - Minimum residence window (`MIN_RESIDENCE = 16`) and hysteresis margin
//     (`HYST_DELTA = 12`) preventing thrashing under noisy/oscillating inputs
//   - Safe `STOP_ADMIT -> DRAIN -> ACK -> PUBLISH` mode transitions waiting for
//     `in_flight_busy_i == 0`
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_personality_ctrl.h"

namespace {

void Step(Vmosaic_personality_ctrl* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void RunPersonalitySuite(Vmosaic_personality_ctrl* dut,
                         mosaic::ClockDriver* clk,
                         mosaic::Reporter* rep) {
  dut->rst_n = 0;
  dut->adaptive_enable_i = 1;
  dut->explicit_mode_i = 0;  // PERS_SCALAR
  dut->in_flight_busy_i = 0;
  dut->pmu_scalar_crit_i = 50;
  dut->pmu_smt_util_i = 20;
  dut->pmu_vec_density_i = 10;
  dut->pmu_cohort_match_i = 10;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  rep->Check(dut->active_mode_o == 0, "starts in PERS_SCALAR mode (0)");
  rep->Check(dut->lane_quota_h0_o == 8 && dut->lane_quota_h1_o == 0,
             "PERS_SCALAR mode allocates 8/0 lane quota");

  // 1. Oscillating / noisy PMU telemetry within residence window or below
  //    hysteresis margin (`HYST_DELTA = 12` above scalar_crit=50) must NOT trigger thrashing switches!
  for (int c = 0; c < 10; ++c) {
    // Delta is +6 above 50 (below HYST_DELTA=12) and within MIN_RESIDENCE=16
    dut->pmu_vec_density_i = (c & 1) ? 56 : 45;
    dut->pmu_cohort_match_i = (c & 1) ? 45 : 55;
    Step(dut, clk);
  }
  rep->Check(dut->switch_count_o == 0 && dut->active_mode_o == 0,
             "hysteresis and residence window suppress thrashing under noisy PMU telemetry");

  // 2. Advance past MIN_RESIDENCE=16 and drive strong RVV phase (`pmu_vec_density_i = 90`)
  //    while holding `in_flight_busy_i = 1` for 3 cycles -> must drain before publishing!
  for (int c = 0; c < 10; ++c) Step(dut, clk);
  dut->pmu_vec_density_i = 90;
  dut->in_flight_busy_i = 1;
  Step(dut, clk);  // enters STOP_ADMIT
  Step(dut, clk);  // enters DRAIN
  Step(dut, clk);  // stays in DRAIN while in_flight_busy_i == 1
  rep->Check(dut->active_mode_o == 0 && dut->admit_enable_o == 0,
             "controller halts admission and waits in DRAIN while in_flight_busy_i == 1");

  // Release in_flight_busy_i -> DRAIN -> ACK -> PUBLISH -> STEADY in RVV mode (3)
  dut->in_flight_busy_i = 0;
  for (int c = 0; c < 4; ++c) Step(dut, clk);
  rep->Check(dut->active_mode_o == 3 && dut->switch_count_o == 1,
             "transitions cleanly to RVV_THROUGHPUT mode (3) after drain");
  rep->Check(dut->lane_quota_h0_o == 8 && dut->lane_quota_h1_o == 0,
             "RVV mode assigns 8 vector lanes to active vector owner");

  // 3. Hold residence window, then transition to COHORT mode (4)
  for (int c = 0; c < 18; ++c) Step(dut, clk);
  dut->pmu_vec_density_i = 20;
  dut->pmu_cohort_match_i = 95;
  for (int c = 0; c < 5; ++c) Step(dut, clk);
  rep->Check(dut->active_mode_o == 4 && dut->switch_count_o == 2,
             "transitions cleanly to COHORT_SPMD mode (4)");
  rep->Check(dut->useful_cycles_o > dut->drain_cycles_o,
             "useful execution cycles exceed drain overhead cycles");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_personality_ctrl dut;

  RunPersonalitySuite(&dut, &clk, &reporter);

  const int cycles = static_cast<int>(clk.cycle());
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
