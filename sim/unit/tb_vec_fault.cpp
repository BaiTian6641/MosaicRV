// Consumer-visible minimum-fault CSR/progress transitions, not resource counters.
#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <exception>
#include <stdexcept>
#include <string>
#include "sim_common.h"
#include "Vmosaic_vec_fault_tb.h"

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_vec_fault_tb d;
  uint64_t cycles = 0;
  auto step = [&]() {
    if (++cycles > options.max_cycles) throw std::runtime_error("fault consumer cycle limit");
    d.clk = 0; d.eval(); d.clk = 1; d.eval(); d.clk = 0; d.eval();
  };
  auto fault = [&](unsigned valid, unsigned e0, unsigned c0, unsigned e1, unsigned c1) {
    d.fault_i = valid;
    d.fault_elem_i = e0 | (uint64_t(e1) << 7);
    d.fault_code_i = c0 | (c1 << 4);
    d.eval();
    rep.Check(d.stop_o, "minimum-fault: stop broadcast on actual producer fault");
    step(); d.fault_i = 0;
  };
  try {
    d.clk = 0; d.rst = 1; d.exec_i = 0; d.release_i = 0;
    d.done_i = 0; d.busy_i = 0; d.fof_i = 0; d.fault_i = 0;
    d.fault_elem_i = 0; d.fault_code_i = 0;
    step(); step(); d.rst = 0; step();
    if (d.slots_o < 2 || d.slots_o > 8) throw std::runtime_error("fault fixture requires F=2..8");
    for (unsigned mode = 0; mode < 5; ++mode) {
      const std::string name = mode == 0 ? "simultaneous-minimum" :
          mode == 1 ? "later-earlier-fault" : mode == 2 ? "fault-on-final-drain" :
          mode == 3 ? "equal-index-first-slot-code" : "fof-minimum-trims-vl";
      d.release_i = 1; step(); d.release_i = 0;
      d.fof_i = mode == 4; d.exec_i = 1; d.busy_i = 1;
      d.done_i = 0; d.fault_i = 0;
      step(); d.exec_i = 0;
      if (mode == 1) {
        fault(1, 6, 1, 0, 0); step(); fault(2, 0, 0, 2, 2);
      } else if (mode == 2) {
        d.done_i = 1; d.busy_i = 0; fault(2, 0, 0, 2, 2);
      } else if (mode == 3) {
        fault(3, 2, 1, 2, 2);
      } else {
        fault(3, 6, 1, 2, 2);
      }
      if (mode != 2) { d.done_i = 1; d.busy_i = 0; step(); }
      d.done_i = 0;
      rep.Check(d.resolved_o && d.vstart_o == 2 && d.trap_code_o == (mode == 3 ? 1 : 2),
                name + ": earliest architectural vstart and matching fault code");
      for (unsigned wait = 0; d.busy_o && wait < 32; ++wait) step();
      rep.Check(!d.busy_o && d.desc_count_o == 2 &&
                mosaic::PackedField(d.desc_bitmap_o, 0, 64) == 3 &&
                mosaic::PackedField(d.desc_bitmap_o, 1, 64) == 0,
                name + ": only lower committed prefix reaches real descriptor");
      if (mode == 4) {
        rep.Check(!d.trap_o && d.retire_o && d.vl_write_o && d.vl_new_o == 2 &&
                  !d.desc_fault_o, name + ": absorbable first-nonzero load fault trims vl");
      } else {
        rep.Check(d.trap_o && !d.retire_o && !d.vl_write_o && d.desc_fault_o &&
                  d.desc_fault_elem_o == 2 && d.desc_fault_code_o == (mode == 3 ? 1 : 2),
                  name + ": exact descriptor fault record prevents retirement");
        rep.Check(d.restart_ready_o && d.restart_vstart_o == 2,
                  name + ": restart comes from actual first-clear descriptor bit");
      }
    }
  } catch (const std::exception& e) {
    rep.Check(false, std::string("fault consumer aborted: ") + e.what());
  }
  d.final();
  return rep.Finish(rep.failures() ? "FAIL" : "PASS", "minimum-fault-state-oracle F=" +
                    std::to_string(d.slots_o));
}
