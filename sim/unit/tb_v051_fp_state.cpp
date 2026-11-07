// ============================================================================
// tb_v051_fp_state.cpp -- CASE=fp.v051_state_acceptance, task V-051.
//
// Verifies architectural FP state (fcsr/frm/fflags), mstatus.FS state machine
// (Off / Initial / Clean / Dirty), precise retire-gated fflags under wrong-path
// traps/flushes, NaN-boxing/unboxing, and multi-context fcsr/frm/fflags
// save-restore isolation.
// ============================================================================

#include "Vmosaic_core_tb.h"

#define main tb_core_fp_base_main
#include "tb_core_fp.cpp"
#undef main

namespace {

void PhaseV051ContextSaveRestore(Vmosaic_core_tb* dut,
                                 mosaic::Reporter* reporter,
                                 const Geometry& g,
                                 const std::string& name) {
  const uint32_t f32_one = 0x3F800000u;
  const uint32_t f32_tie = 0x33800000u;

  Scenario sc;
  Asm asm_(g.reset_vector);
  asm_.LaAbs(31, kDataBase);
  asm_.LaAbs(30, kSlotBase);
  asm_.FsInitial();

  // Memory layout in kDataBase:
  // +0:  boxed f32_one
  // +8:  boxed f32_tie
  // +16: Context A fcsr = (frm=2(RDN) << 5) | 0x09 (DZ|NX) = 0x49
  // +24: Context B fcsr = (frm=3(RUP) << 5) | 0x04 (OF)    = 0x64
  // +32..+95: per-frm operand pool (indexed by frm * 16) so the FP load/add
  //           depends on the CSR readback after writing fcsr.
  sc.Put64(0, 0xFFFF'FFFF'0000'0000ull | f32_one);
  sc.Put64(8, 0xFFFF'FFFF'0000'0000ull | f32_tie);
  sc.Put64(16, 0x49ull);
  sc.Put64(24, 0x64ull);
  for (int mode = 0; mode < 4; mode++) {
    sc.Put64(32ull + 16ull * mode, 0xFFFF'FFFF'0000'0000ull | f32_one);
    sc.Put64(40ull + 16ull * mode, 0xFFFF'FFFF'0000'0000ull | f32_tie);
  }

  // Install Context A fcsr (0x49: frm=RDN, fflags=DZ|NX)
  asm_.Ld(5, 31, 16);
  asm_.Csrrw(0, 0x003, 5);
  // Save Context A fcsr to slot 0
  asm_.Csrr(6, 0x003);
  asm_.Sd(6, 30, 0);

  // Switch to Context B fcsr (0x64: frm=RUP, fflags=OF)
  asm_.Ld(5, 31, 24);
  asm_.Csrrw(0, 0x003, 5);
  asm_.Csrr(9, 0x002);             // read frm back to serialize behind csrrw fcsr
  asm_.Slli(11, 9, 4);             // 16 * frm
  asm_.Add(11, 11, 31);
  asm_.Fld(1, 11, 32);
  asm_.Fld(2, 11, 40);
  // Execute dynamic-mode tie addition under Context B (RUP -> 0x3F800001, adds NX)
  asm_.Farith(0, true, 3, 1, 2, 7);
  asm_.FmvXW(7, 3);
  asm_.Sd(7, 30, 8);   // slot 1: Context B dynamic RUP tie result
  asm_.Csrr(7, 0x003);
  asm_.Sd(7, 30, 16);  // slot 2: Context B fcsr after tie add (0x64 | 0x01 = 0x65)

  // Restore Context A fcsr from slot 0
  asm_.Ld(5, 30, 0);
  asm_.Csrrw(0, 0x003, 5);
  asm_.Csrr(9, 0x002);
  asm_.Sd(9, 30, 24);  // slot 3: restored Context A frm (2 = RDN)
  asm_.Csrr(7, 0x001);
  asm_.Sd(7, 30, 32);  // slot 4: restored Context A fflags (0x09 = DZ|NX)

  // Serialize operands behind restored frm readback
  asm_.Slli(11, 9, 4);
  asm_.Add(11, 11, 31);
  asm_.Fld(4, 11, 32);
  asm_.Fld(5, 11, 40);
  // Execute dynamic-mode tie addition under restored Context A (RDN -> 0x3F800000)
  asm_.Farith(0, true, 6, 4, 5, 7);
  asm_.FmvXW(7, 6);
  asm_.Sd(7, 30, 40);  // slot 5: Context A dynamic RDN tie result
  asm_.Csrr(7, 0x001);
  asm_.Sd(7, 30, 48);  // slot 6: Context A fflags sticky (0x09 | 0x01 = 0x09)
  asm_.Exit();

  for (size_t i = 0; i < asm_.words().size(); ++i) {
    sc.image.Put(g.reset_vector + 4ull * i, asm_.words()[i]);
  }

  RunResult run = Execute(dut, g, name, sc);
  Check(reporter, run.traps.empty(), name + ": context save/restore program has no trap");

  const HostResult rup_tie = HostArith(0, true, f32_one, f32_tie, 3);
  const HostResult rdn_tie = HostArith(0, true, f32_one, f32_tie, 2);

  Check(reporter, run.Slot(0) == 0x49ull,
        name + ": Context A saved fcsr is 0x49, got " + U64(run.Slot(0)));
  Check(reporter, (run.Slot(1) & 0xFFFFFFFFull) == (rup_tie.bits & 0xFFFFFFFFull),
        name + ": Context B dynamic RUP tie result matches host, got " +
            U64(run.Slot(1) & 0xFFFFFFFFull));
  Check(reporter, run.Slot(2) == 0x65ull,
        name + ": Context B fcsr accrued NX onto OF (0x65), got " + U64(run.Slot(2)));
  Check(reporter, run.Slot(3) == 2ull,
        name + ": restored Context A frm is RDN (2), got " + U64(run.Slot(3)));
  Check(reporter, run.Slot(4) == 0x09ull,
        name + ": restored Context A fflags is 0x09 without Context B OF leakage, got " +
            U64(run.Slot(4)));
  Check(reporter, (run.Slot(5) & 0xFFFFFFFFull) == (rdn_tie.bits & 0xFFFFFFFFull),
        name + ": restored Context A dynamic RDN tie result matches host, got " +
            U64(run.Slot(5) & 0xFFFFFFFFull));
  Check(reporter, run.Slot(6) == 0x09ull,
        name + ": restored Context A fflags remains 0x09 after RDN tie add, got " +
            U64(run.Slot(6)));
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  if (options.case_id != "fp.v051_state_acceptance") {
    std::fprintf(stderr, "unexpected --case '%s' (expected fp.v051_state_acceptance)\n",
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

    PhaseArith(&dut, &reporter, geometry, "arith");
    PhaseBoxNaN(&dut, &reporter, geometry, "box-nan");
    PhaseCvt(&dut, &reporter, geometry, "cvt");
    PhaseMem(&dut, &reporter, geometry, "mem");
    PhaseWrongPath(&dut, &reporter, geometry, "wrong-path");
    PhaseFsDirty(&dut, &reporter, geometry, "fs-dirty");
    PhaseFsOff(&dut, &reporter, geometry, "fs-off");
    PhaseFrm(&dut, &reporter, geometry, "frm");
    PhaseFusedAndSqrt(&dut, &reporter, geometry, "fused-sqrt");
    PhaseV051ContextSaveRestore(&dut, &reporter, geometry, "v051-context-isolation");

    detail = "checks=" + Dec(static_cast<uint64_t>(reporter.checks())) +
             " phases=10 seed=" + Dec(options.seed);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "every FP-state contract holds", "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  passed = passed && (reporter.failures() == 0);
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
