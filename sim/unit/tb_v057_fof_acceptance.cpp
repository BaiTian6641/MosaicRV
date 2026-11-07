// sim/unit/tb_v057_fof_acceptance.cpp
//
// CASE=rvv.v057_fof_acceptance (task V-057).
//
// Fault-Only-First (vle<8,16,32,64>ff.v) Acceptance Suite:
//   - Runs the fault-only-first and element-fault verification suite in
//     RunVecRestartCase:
//       * Element 0 fault raises a precise synchronous load fault with
//         vstart=0 and vl unchanged.
//       * Element k > 0 fault does NOT raise an exception, sets vl=k,
//         vstart=0, writes elements 0..k-1, and leaves elements >= k untouched.
//       * Non-FOF forms (strided load, unit store) never absorb faults even if
//         fof is asserted.
//   - Adds PhaseV057ExplicitFofSweep across SEW in {8, 16, 32, 64} verifying
//     element-0 synchronous trap vs element-k>0 vl truncation across all element
//     widths.

#include "Vmosaic_vec_tb.h"

#define main tb_vec_base_main
#include "tb_vec.cpp"
#undef main

namespace {

void PhaseV057ExplicitFofSweep(Vmosaic_vec_tb* dut, ClockDriver* clk, Reporter* rep) {
  Cfg cfg(dut, clk);
  Vec vec(dut, clk);
  LsuMem mem;
  Lsu lsu(dut, clk);
  lsu.BindMem(&mem);

  // Explicit verification across SEW in {8, 16, 32, 64} of:
  //   1. FOF fault at element 0 -> synchronous trap (rst_trap=true, rst_vstart=0, rst_fof_trim=false)
  //   2. FOF fault at element k > 0 -> no trap (rst_trap=false, rst_fof_trim=true, rst_vl_new=k)
  for (int sew_l = 3; sew_l <= 6; ++sew_l) {
    const int vl = (sew_l == 6) ? 2 : 4;
    const int be = 1 << (sew_l - 3);
    for (int fault_elem = 0; fault_elem < vl; ++fault_elem) {
      mem.OneRam();
      mem.ResetCounters();
      RstCfg R;
      R.mode = LS_UNIT;
      R.we = false;
      R.fof = true;
      R.sew_l = sew_l;
      R.lmul = 0;
      R.vl = vl;
      R.vd = 8;
      R.base = 0xA800 + 0x100 * (sew_l - 3) + 0x20 * fault_elem;
      lsu.ClearReqs();
      RstAlloc(&lsu, vl, 0, Vtypei(SewField(sew_l), 0));

      HostVrf vf;
      std::vector<uint64_t> old(static_cast<size_t>(vl), 0);
      for (int i = 0; i < vl; ++i) {
        old[static_cast<size_t>(i)] = Pat(41 * i + 7 * sew_l) & MaskW(1 << sew_l);
        vec.Prime(vf, R.vd, i, sew_l, 0, old[static_cast<size_t>(i)]);
      }

      RstResult res = RstRunMacro(&cfg, &vec, &lsu, &mem, R, 0, fault_elem, RC_PAGE, -1);
      const std::string tag = "v057.fof.sew" + Dec(1 << sew_l) + ".elem" + Dec(fault_elem);
      if (fault_elem == 0) {
        rep->Check(res.o.rst_trap && res.o.rst_vstart == 0 && !res.o.rst_fof_trim &&
                       !res.o.rst_vl_write,
                   tag + ": element-0 fault traps synchronously with vstart=0 and no vl trim");
      } else {
        rep->Check(!res.o.rst_trap && res.o.rst_fof_trim && res.o.rst_vl_write &&
                       res.o.rst_vl_new == fault_elem,
                   tag + ": element-" + Dec(fault_elem) +
                       " fault trims vl to " + Dec(fault_elem) + " without trapping");
        bool dest_ok = true;
        for (int e = 0; e < vl; ++e) {
          const uint64_t got = vec.MemRead(R.vd, e, sew_l, 0);
          const uint64_t want =
              (e < fault_elem)
                  ? (mem.Elem(R.base + static_cast<uint64_t>(e * be), be) & MaskW(1 << sew_l))
                  : old[static_cast<size_t>(e)];
          if (got != want) dest_ok = false;
        }
        rep->Check(dest_ok, tag + ": prefix 0..k-1 written and suffix k..vl-1 preserved");
      }
      RstRelease(&lsu);
    }
  }
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  if (options.case_id != "rvv.v057_fof_acceptance") {
    std::fprintf(stderr, "unexpected --case '%s' (expected rvv.v057_fof_acceptance)\n",
                 options.case_id.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  ClockDriver clk;
  Vmosaic_vec_tb dut;
  Dut unit(&dut, &clk, &reporter);
  RstCoverage rst_cov;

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
    PhaseV057ExplicitFofSweep(&dut, &clk, &reporter);

    reporter.Check(rst_cov.fof_cells >= 12, "v057: FOF cells exercised");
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
                             " fof_cells=" + Dec(rst_cov.fof_cells) +
                             " intr_cells=" + Dec(rst_cov.intr_cells) +
                             " restart_cells=" + Dec(rst_cov.restart_cells) +
                             " cycles=" + Dec(cycles));
}
