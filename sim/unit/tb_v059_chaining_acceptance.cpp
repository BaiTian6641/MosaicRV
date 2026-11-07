// sim/unit/tb_v059_chaining_acceptance.cpp
//
// CASE=rvv.v059_chaining_acceptance (task V-059).
//
// Element-Granular Vector Chaining and Hazard Stress Suite:
//   - Runs RunVecChainCase (load->ALU, ALU->ALU, ALU->store chaining across
//     ascending, descending, and interleaved producer element orders;
//     chain_en=1 vs chain_en=0 bit-exact architectural equivalence;
//     WAR hazard prevention; v0 mask hazard stalling; wrong-generation /
//     canceled producer packet rejection; and producer element-fault rollback).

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
  if (options.case_id != "rvv.v059_chaining_acceptance") {
    std::fprintf(stderr, "unexpected --case '%s' (expected rvv.v059_chaining_acceptance)\n",
                 options.case_id.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  ClockDriver clk;
  Vmosaic_vec_tb dut;
  Dut unit(&dut, &clk, &reporter);
  ChainCov chain_cov;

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

    RunVecChainCase(&dut, &clk, &reporter, &chain_cov);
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
                             " orders=" + Dec(chain_cov.order_cells) +
                             " cycles_on=" + Dec(chain_cov.cycles_on) +
                             " cycles_off=" + Dec(chain_cov.cycles_off) +
                             " fwd_on=" + Dec(chain_cov.fwd_on) +
                             " fwd_off=" + Dec(chain_cov.fwd_off) +
                             " stall_on=" + Dec(chain_cov.stall_on) +
                             " stall_off=" + Dec(chain_cov.stall_off) +
                             " pkt_on=" + Dec(chain_cov.pkt_on) +
                             " pkt_off=" + Dec(chain_cov.pkt_off) +
                             " pre_on=" + Dec(chain_cov.pre_on) +
                             " pre_off=" + Dec(chain_cov.pre_off) +
                             " cycles=" + Dec(cycles));
}
