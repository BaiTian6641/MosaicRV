// ============================================================================
// tb_v056_memory_packet.cpp -- CASE=rvv.v056_memory_packet_acceptance,
// task V-056.
//
// Verifies RVV memory packetization across unit-stride, strided (+/-/0),
// indexed (ordered/unordered), segment (nf=2..8), whole-register, and mask
// memory addressing modes, EEW != SEW, EMUL boundaries, masked-off
// non-faulting elements, region-boundary coalescing, and reversible
// instruction->element->beat->result mapping.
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
  LsuCoverage lsu_cov;
  CoalCoverage coal_cov;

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

    RunLsuCase(&dut, &clk, &reporter, &lsu_cov);

    reset4();
    RunCoalCase(&dut, &clk, &reporter, &coal_cov);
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
  return reporter.Finish("PASS", "checks=" + Dec(reporter.checks()) + " modes=" +
                                     Dec(lsu_cov.modes) + " lsu_cells=" +
                                     Dec(lsu_cov.cells) + " coal_cells=" +
                                     Dec(coal_cov.cells) + " merged=" +
                                     Dec(coal_cov.merged_cells) + " cycles=" +
                                     Dec(cycles));
}
