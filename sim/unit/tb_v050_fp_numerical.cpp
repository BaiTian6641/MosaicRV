// sim/unit/tb_v050_fp_numerical.cpp
//
// CASE=fp.v050_numerical_acceptance (task V-050).
//
// Scalar F and D Numerical, Rounding, Special-Value, and FMA Acceptance:
//   - Runs all 16 phases of the scalar FPU acceptance suite (reset-state, ties,
//     subnormal-and-flags, tininess-after-rounding, nan-policy, conversions,
//     misc, latency, backpressure, flush, fma-sd, fma-nv-precedence, sqrt-sd,
//     fma-sqrt-div-h, identity-h, and random soak).
//   - Adds PhaseV050Directed256: 256 deterministic directed F/D test vectors
//     sweeping special values, rounding modes, conversions, comparisons, and
//     explicitly proving fused multiply-add single rounding differs from
//     unfused mul+add where IEEE-754 requires a single rounding step.

#include "Vmosaic_fpu_tb.h"

#define main tb_fpu_base_main
#include "tb_fpu.cpp"
#undef main

namespace {

void PhaseV050Directed256(Harness* h, Dut* d, mosaic::Reporter* r) {
  h->Phase("v050_directed_256");

  // 1. Explicit single-rounding proof for FMA vs unfused MUL + ADD:
  //    In double precision, a = 1 + 2^-52 (0x3FF0000000000001),
  //    b = 1 - 2^-52 (0x3FEFFFFFFFFFFFFE), c = -1.0 (0xBFF0000000000000).
  //    Exact product a*b = 1 - 2^-104.
  //    Unfused: mul(a, b) rounds to 1.0 (with NX=1), then add(1.0, -1.0) = +0.0.
  //    Fused fmadd(a, b, c): (1 - 2^-104) - 1 = -2^-104 != 0 (-0x3970000000000000).
  {
    const Issued mul_d = d->Issue("v050.unfused.mul.d", FP_MUL, false, RM_RNE,
                                  false, false, D_ONEP, 0x3FEFFFFFFFFFFFFEull);
    const Issued add_d = d->Issue("v050.unfused.add.d", FP_ADD, false, RM_RNE,
                                  false, false, mul_d.bits, D_NEGONE);
    const Issued fma_d = d->Issue("v050.fused.fma.d", FP_MADD, false, RM_RNE,
                                  false, false, D_ONEP, 0x3FEFFFFFFFFFFFFEull,
                                  D_NEGONE);
    const Expect exp_fma_d = ExpectFma(false, FP_MADD, D_ONEP, 0x3FEFFFFFFFFFFFFEull,
                                       D_NEGONE, RM_RNE);
    r->Check(add_d.bits == D_PZERO,
             "v050.unfused.d: unfused mul+add rounds intermediate product to 1.0 and cancels to +0.0");
    r->Check(fma_d.bits == exp_fma_d.bits && fma_d.bits != add_d.bits,
             "v050.fused.d: fused fmadd.d preserves exact -2^-104 residual (single rounding)");

    const Issued mul_s = d->Issue("v050.unfused.mul.s", FP_MUL, true, RM_RNE,
                                  false, false, S_ONEP, 0x3F7FFFFEu);
    const Issued add_s = d->Issue("v050.unfused.add.s", FP_ADD, true, RM_RNE,
                                  false, false, mul_s.bits, S_NEGONE);
    const Issued fma_s = d->Issue("v050.fused.fma.s", FP_MADD, true, RM_RNE,
                                  false, false, S_ONEP, 0x3F7FFFFEu, S_NEGONE);
    const Expect exp_fma_s = ExpectFma(true, FP_MADD, S_ONEP, 0x3F7FFFFEu,
                                       S_NEGONE, RM_RNE);
    r->Check((add_s.bits & 0xFFFFFFFFull) == S_PZERO,
             "v050.unfused.s: unfused mul+add cancels to +0.0");
    r->Check((fma_s.bits & 0xFFFFFFFFull) == (exp_fma_s.bits & 0xFFFFFFFFull) &&
                 fma_s.bits != add_s.bits,
             "v050.fused.s: fused fmadd.s preserves exact -2^-46 residual (single rounding)");
  }

  // 2. 256-case directed numerical matrix across F and D, rounding modes,
  //    special values (+0, -0, subnormal, normal, +inf, -inf, qNaN, sNaN),
  //    conversions, and comparisons.
  const uint32_t s_vals[8] = {
      S_PZERO, S_NZERO, S_MINSUB, S_ONE,
      S_ONEP,  S_PINF,  S_QNAN,   S_SNAN,
  };
  const uint64_t d_vals[8] = {
      D_PZERO, D_NZERO, D_MINSUB, D_ONE,
      D_ONEP,  D_PINF,  D_QNAN,   D_SNAN,
  };
  const uint8_t rms[4] = {RM_RNE, RM_RTZ, RM_RDN, RM_RUP};
  const uint8_t ops[4] = {FP_ADD, FP_SUB, FP_MUL, FP_DIV};

  int count = 0;
  for (int i = 0; i < 8; ++i) {
    for (int j = 0; j < 8; ++j) {
      const uint8_t rm = rms[(i + j) % 4];
      const uint8_t op = ops[(i * 3 + j) % 4];
      // Single-precision directed case (64 cases)
      {
        const std::string name = "v050.s256." + Dec(count);
        d->Check(name,
                 d->Issue(name, op, true, rm, false, false, s_vals[i], s_vals[j]),
                 OracleFor(op, true, rm, false, false, s_vals[i], s_vals[j]));
        ++count;
      }
      // Double-precision directed case (64 cases)
      {
        const std::string name = "v050.d256." + Dec(count);
        d->Check(name,
                 d->Issue(name, op, false, rm, false, false, d_vals[i], d_vals[j]),
                 OracleFor(op, false, rm, false, false, d_vals[i], d_vals[j]));
        ++count;
      }
      // Single-precision FMA directed case across all 5 rounding modes (64 cases)
      {
        const uint8_t fma_rm = static_cast<uint8_t>((i + j) % 5);
        const uint32_t c_s = s_vals[(i + 2 * j) % 8];
        const std::string name = "v050.fma_s256." + Dec(count);
        d->Check(name,
                 d->Issue(name, FP_MADD, true, fma_rm, false, false, s_vals[i],
                          s_vals[j], c_s),
                 ExpectFma(true, FP_MADD, s_vals[i], s_vals[j], c_s, fma_rm));
        ++count;
      }
      // Double-precision comparison/conversion directed case (64 cases)
      {
        const std::string name = "v050.cmp_cvt256." + Dec(count);
        if ((i + j) % 2 == 0) {
          d->Check(name + ".eq",
                   d->Issue(name + ".eq", FP_CMP_EQ, false, RM_RNE, false, false,
                            d_vals[i], d_vals[j]),
                   OracleFor(FP_CMP_EQ, false, RM_RNE, false, false, d_vals[i],
                             d_vals[j]));
        } else {
          const Issued up = d->Issue(name + ".ds", FP_CVT_SF, true, RM_RNE,
                                     false, false, s_vals[i], 0);
          const Issued dn = d->Issue(name + ".sd", FP_CVT_FS, false, RM_RNE,
                                     false, false, up.bits, 0);
          if (!IsNaN64(s_vals[i], true)) {
            r->Check(dn.bits == s_vals[i],
                     name + ": fcvt.d.s -> fcvt.s.d round-trip preserves exact FP32 value");
          } else {
            r->Check(dn.bits == S_QNAN,
                     name + ": fcvt.d.s -> fcvt.s.d canonicalizes NaN");
          }
        }
        ++count;
      }
    }
  }
  r->Check(count == 256, "v050.directed_256: all 256 directed cases executed");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  if (options.case_id != "fp.v050_numerical_acceptance") {
    std::fprintf(stderr, "unexpected --case '%s' (expected fp.v050_numerical_acceptance)\n",
                 options.case_id.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options, std::string("Verilator ") +
                                         Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_fpu_tb dut;
  Harness harness(&dut, &clk, &reporter, options.max_cycles);
  Dut unit(&harness, &reporter);

  std::string detail;
  bool aborted = false;
  try {
    harness.Reset(4);
    const uint32_t rob_w = dut.o_rob_index_w;
    const uint32_t gen_w = dut.o_rob_gen_w;
    const uint32_t uop_w = dut.o_uop_index_w;
    if (rob_w == 0 || rob_w > 32 || gen_w == 0 || gen_w > 32 || uop_w == 0 || uop_w > 32) {
      Stop("geometry", "the DUT reported an unusable identity width");
    }
    harness.Masks((1ull << rob_w) - 1ull, (1ull << gen_w) - 1ull, (1ull << uop_w) - 1ull);

    harness.Phase("reset-state");
    PhaseResetState(&harness, &unit, &reporter);
    harness.Phase("ties");
    PhaseTies(&harness, &unit, &reporter);
    harness.Phase("subnormal-and-flags");
    PhaseFlagsAndSubnormal(&harness, &unit, &reporter);
    harness.Phase("tininess-after-rounding");
    PhaseTininessAfterRounding(&harness, &unit, &reporter);
    harness.Phase("nan-policy");
    PhaseNaN(&harness, &unit, &reporter);
    harness.Phase("conversions");
    PhaseConversions(&harness, &unit, &reporter);
    harness.Phase("misc");
    PhaseMisc(&harness, &unit, &reporter);
    harness.Phase("latency");
    PhaseLatency(&harness, &unit, &reporter);
    harness.Phase("backpressure");
    PhaseBackpressure(&harness, &unit, &reporter);
    harness.Phase("flush");
    PhaseFlush(&harness, &unit, &reporter);
    harness.Phase("fma-sd");
    PhaseFmaSD(&harness, &unit, &reporter);
    harness.Phase("fma-nv-precedence");
    PhaseFmaNvPrecedence(&harness, &unit, &reporter);
    harness.Phase("sqrt-sd");
    PhaseSqrtSD(&harness, &unit, &reporter);
    harness.Phase("fma-sqrt-div-h");
    PhaseHalfNumeric(&harness, &unit, &reporter);
    harness.Phase("identity-h");
    PhaseNumericIdentity(&harness, &unit, &reporter);
    harness.Phase("random");
    PhaseRandom(&harness, &unit, &reporter, static_cast<uint32_t>(options.seed), 4000);
    PhaseV050Directed256(&harness, &unit, &reporter);

    const Obs fin = harness.Cycle(Stim{});
    reporter.Check(fin.accepted == fin.completed + fin.cancelled,
                   "final conservation: accepted=" + Dec(fin.accepted) +
                       " completed=" + Dec(fin.completed) + " cancelled=" +
                       Dec(fin.cancelled));
    detail = "checks=" + Dec(reporter.checks()) + " phases=17 accepted=" +
             Dec(fin.accepted) + " completed=" + Dec(fin.completed) +
             " cancelled=" + Dec(fin.cancelled) + " cycles=" + Dec(harness.cycles());
  } catch (const Abort& a) {
    reporter.Mismatch(a.what, "the campaign to finish", "it stopped");
    detail = "aborted: " + a.what;
    aborted = true;
  }

  const bool passed = !aborted && reporter.failures() == 0;
  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
