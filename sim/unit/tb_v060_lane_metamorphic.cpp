// sim/unit/tb_v060_lane_metamorphic.cpp
//
// CASE=rvv.v060_lane_metamorphic (task V-060).
//
// Lane-Count Metamorphic Equivalence and Dynamic Lane Resize Verification:
//   - Runs all 8 integrated core phases of tb_core_vec.cpp (PhaseVsOff,
//     PhaseArith, PhaseNarrowLoad, PhaseRestart, PhaseScalar, PhaseLaneFull,
//     PhaseLaneReduced, PhaseLaneBoundary).
//   - Adds PhaseV060MetamorphicQuotas: executes the same multi-macro RVV
//     workload across physical lane quotas {8, 4, 2} (when kPhysicalVecSlots > 1)
//     and verifies bit-exact architectural memory equivalence, invariant
//     VLEN=128 / vlenb=16 / vl, zero activity on inactive lanes >= quota, and
//     clean boundary resize acknowledgment.

#include "Vmosaic_core_tb.h"

#define main tb_core_vec_base_main
#include "tb_core_vec.cpp"
#undef main

namespace {

void PhaseV060MetamorphicQuotas(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                                const Geometry& g) {
  // Build a deterministic vector workload exercising e16/m1 load, vadd.vv,
  // and store across two 8-element vectors (16 elements total), then run it
  // under quotas 8, 4, and 2 (clamped to kPhysicalVecSlots) and compare every
  // architectural output word and CSR snapshot.
  Scenario sc;
  for (int i = 0; i < 8; i++) {
    sc.Put16(static_cast<uint64_t>(i) * 2, static_cast<uint16_t>(0x1100u + i * 0x0103u));
    sc.Put16(32 + static_cast<uint64_t>(i) * 2, static_cast<uint16_t>(0x0205u + i * 0x0051u));
  }
  Asm a(g.reset_vector);
  a.Csrr(5, 0x300);
  a.Ori(5, 5, 0x200);
  a.Csrrw(0, 0x300, 5);
  a.Vsetvli(7, 0, 0x08);          // e16, m1, AVL=x0 -> vl=8
  a.LaAbs(10, kDataBase + 0);
  a.LaAbs(11, kDataBase + 32);
  a.LaAbs(12, kDataBase + 64);
  a.LaAbs(13, kDataBase + 80);
  a.Vle16(0, 10);
  a.Vle16(1, 11);
  a.VaddVv(2, 0, 1);
  a.VaddVv(3, 2, 1);
  a.Vse16(2, 12);
  a.Vse16(3, 13);
  a.LaAbs(6, kSlotBase);
  a.Csrr(5, 0xC20);               // vl
  a.Sd(5, 6, 0);
  a.Csrr(5, 0xC21);               // vtype
  a.Sd(5, 6, 8);
  a.Csrr(5, 0xC22);               // vlenb
  a.Sd(5, 6, 16);
  a.Exit();
  for (size_t i = 0; i < a.words().size(); i++) {
    sc.image.Put(g.reset_vector + 4ull * i, a.words()[i]);
  }

  const uint32_t quotas[3] = {
      kPhysicalVecSlots,
      kPhysicalVecSlots > 1 ? 4u : 1u,
      kPhysicalVecSlots > 1 ? 2u : 1u,
  };
  RunResult runs[3];
  for (int qi = 0; qi < 3; ++qi) {
    ResizeRun rr = ExecuteResize(dut, reporter, g,
                                 "v060-quota-" + std::to_string(quotas[qi]),
                                 sc, quotas[qi], false);
    runs[qi] = rr.run;
    Check(reporter, runs[qi].traps.empty(),
          "v060-quota-" + std::to_string(quotas[qi]) + ": no trap taken");
    Check(reporter, runs[qi].Slot(0) == 8,
          "v060-quota-" + std::to_string(quotas[qi]) + ": vl == 8");
    Check(reporter, runs[qi].Slot(2) == 16,
          "v060-quota-" + std::to_string(quotas[qi]) + ": vlenb == 16");
    Check(reporter, runs[qi].lane_quota == quotas[qi],
          "v060-quota-" + std::to_string(quotas[qi]) + ": committed lane quota matches");
    bool inactive_quiet = true;
    for (unsigned l = quotas[qi]; l < 8; ++l) {
      if (runs[qi].lane_elem[l] != 0) inactive_quiet = false;
    }
    Check(reporter, inactive_quiet,
          "v060-quota-" + std::to_string(quotas[qi]) +
              ": inactive physical lanes >= quota publish zero element completions");
  }

  // Metamorphic equivalence across all 3 quota runs.
  for (int qi = 1; qi < 3; ++qi) {
    Check(reporter, runs[qi].Slot(0) == runs[0].Slot(0),
          "v060 metamorphic: vl invariant across quota " + std::to_string(quotas[qi]));
    Check(reporter, runs[qi].Slot(1) == runs[0].Slot(1),
          "v060 metamorphic: vtype invariant across quota " + std::to_string(quotas[qi]));
    Check(reporter, runs[qi].Slot(2) == runs[0].Slot(2),
          "v060 metamorphic: vlenb invariant across quota " + std::to_string(quotas[qi]));
    for (int i = 0; i < 16; ++i) {
      const uint64_t off = 64 + static_cast<uint64_t>(i) * 2;
      Check(reporter, runs[qi].Data16(off) == runs[0].Data16(off),
            "v060 metamorphic: output halfword[" + std::to_string(i) +
                "] identical between quota " + std::to_string(quotas[0]) +
                " and quota " + std::to_string(quotas[qi]));
    }
  }
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  if (options.case_id != "rvv.v060_lane_metamorphic") {
    std::fprintf(stderr, "unexpected --case '%s' (expected rvv.v060_lane_metamorphic)\n",
                 options.case_id.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);
    if (geometry.reset_vector != MOSAIC_RESET_VECTOR) {
      Fail("geometry", "the reset vector is not the profile's");
    }
    if (geometry.xlen != 64) Fail("geometry", "the profile is not 64-bit");

    PhaseVsOff(&dut, &reporter, geometry, "vs-off");
    RunResult vec = PhaseArith(&dut, &reporter, geometry, "arith");
    PhaseNarrowLoad(&dut, &reporter, geometry, "narrow-load");
    PhaseRestart(&dut, &reporter, geometry, "restart");
    RunResult scalar = PhaseScalar(&dut, &reporter, geometry, "scalar");
    for (int i = 0; i < 4; i++) {
      const uint64_t off = static_cast<uint64_t>(i) * 4;
      Check(&reporter, vec.Data32(32 + off) == scalar.Data32(128 + off),
            std::string("on/off: C[") + std::to_string(i) +
                "] is identical vector vs scalar");
    }

    RunResult lane_full = PhaseLaneFull(&dut, &reporter, geometry, "lane-full");
    ResizeRun lane_reduced = PhaseLaneReduced(&dut, &reporter, geometry, "lane-reduced");
    ResizeRun lane_resize = PhaseLaneBoundary(&dut, &reporter, geometry, "lane-resize");
    for (int i = 0; i < 4; i++) {
      Check(&reporter,
            lane_full.Data16(64 + static_cast<uint64_t>(i) * 2) ==
                lane_reduced.run.Data16(96 + static_cast<uint64_t>(i) * 2),
            std::string("lane equivalence: C[") + std::to_string(i) +
                "] of the full-share run equals the first reduced-share workload");
      Check(&reporter,
            lane_full.Data16(64 + static_cast<uint64_t>(4 + i) * 2) ==
                lane_reduced.run.Data16(112 + static_cast<uint64_t>(i) * 2),
            std::string("lane equivalence: C[") + std::to_string(4 + i) +
                "] of the full-share run equals the second reduced-share workload");
    }

    PhaseV060MetamorphicQuotas(&dut, &reporter, geometry);

    detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
             " phases=9 seed=" + Dec(options.seed) +
             " vec_cycles=" + Dec(vec.cycles) +
             " scalar_cycles=" + Dec(scalar.cycles) +
             " full_quota=" + Dec(lane_full.lane_quota) +
             " reduced_quota=" + Dec(lane_reduced.run.lane_quota) +
             " resize_quota=" + Dec(lane_resize.run.lane_quota) +
             " resizes=" + Dec(lane_resize.run.lane_publish_ctr) +
             " acks=" + Dec(lane_resize.run.lane_ack_ctr);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "every vector-integration claim holds on this machine",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  passed = passed && (reporter.failures() == 0);
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
