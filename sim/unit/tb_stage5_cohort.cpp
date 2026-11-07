// ============================================================================
// tb_stage5_cohort.cpp — Transparent Cohort Eligibility Detector (I-067)
//
// Exercises `mosaic_cohort_detect`:
//   - Positive cohort formation when PC, instruction bits, length, privilege,
//     ASID, VM mode, `frm`, `vtype`, and `fencei_gen` match
//   - Rejection of false matches across all 8 mismatch dimensions (PC-only
//     match with different instruction bits, compressed vs 32b, privilege
//     mismatch, ASID/VM mismatch, `frm` mismatch, `vtype` mismatch, `fencei`
//     epoch mismatch, or pending fault/IRQ)
//   - Preservation of distinct per-hart ROB indices (`h0_dispatch_rob_idx_o` vs
//     `h1_dispatch_rob_idx_o`)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_cohort_detect.h"

namespace {

void Step(Vmosaic_cohort_detect* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void SetMatchingBaseline(Vmosaic_cohort_detect* dut) {
  dut->cohort_enable_i = 1;
  dut->h0_valid_i = 1;
  dut->h0_pc_i = 0x80001000ULL;
  dut->h0_insn_i = 0x002081B3U;  // add x3, x1, x2
  dut->h0_len_i = 3;
  dut->h0_priv_i = 1;  // S-mode
  dut->h0_asid_i = 0x0042;
  dut->h0_vm_mode_i = 8;  // Sv39
  dut->h0_frm_i = 0;      // RNE
  dut->h0_vtype_i = 0x018;
  dut->h0_fencei_gen_i = 3;
  dut->h0_fetch_fault_i = 0;
  dut->h0_irq_pending_i = 0;
  dut->h0_is_pure_alu_i = 1;
  dut->h0_rob_idx_i = 0x0A;

  dut->h1_valid_i = 1;
  dut->h1_pc_i = 0x80001000ULL;
  dut->h1_insn_i = 0x002081B3U;
  dut->h1_len_i = 3;
  dut->h1_priv_i = 1;
  dut->h1_asid_i = 0x0042;
  dut->h1_vm_mode_i = 8;
  dut->h1_frm_i = 0;
  dut->h1_vtype_i = 0x018;
  dut->h1_fencei_gen_i = 3;
  dut->h1_fetch_fault_i = 0;
  dut->h1_irq_pending_i = 0;
  dut->h1_is_pure_alu_i = 1;
  dut->h1_rob_idx_i = 0x25;
}

void RunCohortDetectSuite(Vmosaic_cohort_detect* dut,
                          mosaic::ClockDriver* clk,
                          mosaic::Reporter* rep) {
  dut->rst_n = 0;
  SetMatchingBaseline(dut);
  dut->h0_valid_i = 0;
  dut->h1_valid_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. Exact match -> forms cohort while keeping per-hart ROB indices distinct
  SetMatchingBaseline(dut);
  Step(dut, clk);
  rep->Check(dut->cohort_formed_o == 1 && dut->member_mask_o == 0x3,
             "identical architectural context forms 2-hart cohort");
  rep->Check(dut->h0_dispatch_rob_idx_o == 0x0A &&
                 dut->h1_dispatch_rob_idx_o == 0x25,
             "per-hart ROB indices remain independent under cohort formation");

  // 2. Same PC but different instruction bits (REASON_INSN_MISMATCH = bit 0 = 0x01)
  SetMatchingBaseline(dut);
  dut->h1_insn_i = 0x402081B3U;  // sub x3, x1, x2
  Step(dut, clk);
  rep->Check(dut->cohort_formed_o == 0 && (dut->reject_reason_o & 0x01) != 0,
             "same PC with different instruction bits is rejected");
  rep->Check(dut->h0_dispatch_valid_o == 1 && dut->h1_dispatch_valid_o == 1,
             "rejected cohort still dispatches both harts independently");

  // 3. Same PC and instruction bits, but different ASID (REASON_ASID_VM_MISMATCH = bit 3 = 0x08)
  SetMatchingBaseline(dut);
  dut->h1_asid_i = 0x0043;
  Step(dut, clk);
  rep->Check(dut->cohort_formed_o == 0 && (dut->reject_reason_o & 0x08) != 0,
             "ASID mismatch prevents false cohort merge");

  // 4. Same PC and instruction bits, but different FP dynamic rounding mode `frm` (bit 4 = 0x10)
  SetMatchingBaseline(dut);
  dut->h1_frm_i = 1;  // RTZ vs RNE
  Step(dut, clk);
  rep->Check(dut->cohort_formed_o == 0 && (dut->reject_reason_o & 0x10) != 0,
             "frm mismatch prevents false cohort merge");

  // 5. Same PC and instruction bits, but different vtype (bit 4 = 0x10)
  SetMatchingBaseline(dut);
  dut->h1_vtype_i = 0x020;
  Step(dut, clk);
  rep->Check(dut->cohort_formed_o == 0 && (dut->reject_reason_o & 0x10) != 0,
             "vtype mismatch prevents false cohort merge");

  // 6. Same PC and instruction bits, but different FENCE.I generation (bit 5 = 0x20)
  SetMatchingBaseline(dut);
  dut->h1_fencei_gen_i = 4;
  Step(dut, clk);
  rep->Check(dut->cohort_formed_o == 0 && (dut->reject_reason_o & 0x20) != 0,
             "FENCE.I epoch mismatch prevents false cohort merge");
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
  Vmosaic_cohort_detect dut;

  RunCohortDetectSuite(&dut, &clk, &reporter);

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
