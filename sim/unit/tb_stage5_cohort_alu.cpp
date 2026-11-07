// ============================================================================
// tb_stage5_cohort_alu.cpp — Cohort ALU Execution Engine (I-068)
//
// Exercises `mosaic_cohort_alu`:
//   - Independent per-member operand computation (`rs1_vec_i`, `rs2_vec_i`)
//   - Inactive lanes (`member_mask_i[l] == 0`) and killed lanes
//     (`member_kill_i[l] == 1`) produce zero writeback side effects
//   - Member-specific fault isolation (`member_fault_in_i[l]`) without
//     contaminating healthy cohort members
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_cohort_alu.h"

namespace {

template <typename WidePort>
void SetWide64(WidePort& port, int lane, uint64_t val) {
  port[lane * 2] = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[lane * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

void Step(Vmosaic_cohort_alu* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void RunCohortAluSuite(Vmosaic_cohort_alu* dut,
                       mosaic::ClockDriver* clk,
                       mosaic::Reporter* rep) {
  dut->rst_n = 0;
  dut->issue_valid_i = 0;
  dut->template_op_i = 0;
  dut->member_mask_i = 0;
  dut->member_kill_i = 0;
  dut->member_fault_in_i = 0;
  dut->rob_idx_vec_i = 0;
  dut->prd_vec_i = 0;
  for (int l = 0; l < 4; ++l) {
    SetWide64(dut->rs1_vec_i, l, 0);
    SetWide64(dut->rs2_vec_i, l, 0);
  }
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. Issue shared ADD template across 3 active members (lanes 0, 1, 2; lane 3 inactive)
  dut->issue_valid_i = 1;
  dut->template_op_i = 0;  // ADD
  dut->member_mask_i = 0x7;  // lanes 0, 1, 2 active; lane 3 inactive
  dut->member_kill_i = 0x0;
  dut->member_fault_in_i = 0x0;

  SetWide64(dut->rs1_vec_i, 0, 100ULL);
  SetWide64(dut->rs2_vec_i, 0, 23ULL);
  SetWide64(dut->rs1_vec_i, 1, 0x1000ULL);
  SetWide64(dut->rs2_vec_i, 1, 0x0555ULL);
  SetWide64(dut->rs1_vec_i, 2, 0xFFFF0000ULL);
  SetWide64(dut->rs2_vec_i, 2, 0x00001234ULL);
  SetWide64(dut->rs1_vec_i, 3, 0xDEADULL);
  SetWide64(dut->rs2_vec_i, 3, 0xBEEFULL);

  dut->rob_idx_vec_i = (0x01U) | (0x12U << 6) | (0x23U << 12) | (0x34U << 18);
  dut->prd_vec_i = (0x05U) | (0x16U << 7) | (0x27U << 14) | (0x38U << 21);

  Step(dut, clk);
  dut->issue_valid_i = 0;

  rep->Check(dut->wb_valid_o == 0x7,
             "only active member lanes 0..2 assert wb_valid_o (lane 3 silent)");
  rep->Check(mosaic::PackedField(dut->wb_data_vec_o, 0, 64) == 123ULL,
             "lane 0 computes its own operand sum (123)");
  rep->Check(mosaic::PackedField(dut->wb_data_vec_o, 1, 64) == 0x1555ULL,
             "lane 1 computes its own operand sum (0x1555, not lane 0 copy)");
  rep->Check(mosaic::PackedField(dut->wb_data_vec_o, 2, 64) == 0xFFFF1234ULL,
             "lane 2 computes its own operand sum (0xFFFF1234)");
  rep->Check(mosaic::PackedField(dut->wb_data_vec_o, 3, 64) == 0ULL,
             "inactive lane 3 produces zero data");

  // 2. Fault in lane 1 and kill in lane 2 -> lane 0 still retires normally,
  //    lane 1 faults without writing data, lane 2 is suppressed
  dut->issue_valid_i = 1;
  dut->template_op_i = 1;  // SUB
  dut->member_mask_i = 0x7;
  dut->member_kill_i = 0x4;      // kill lane 2
  dut->member_fault_in_i = 0x2;  // fault on lane 1
  SetWide64(dut->rs1_vec_i, 0, 90ULL);
  SetWide64(dut->rs2_vec_i, 0, 40ULL);
  SetWide64(dut->rs1_vec_i, 1, 90ULL);
  SetWide64(dut->rs2_vec_i, 1, 40ULL);
  Step(dut, clk);
  dut->issue_valid_i = 0;

  rep->Check(dut->wb_valid_o == 0x1,
             "only un-faulted un-killed lane 0 writes back");
  rep->Check(dut->wb_fault_o == 0x2,
             "fault is isolated to lane 1 (not broadcast to lane 0)");
  rep->Check(mosaic::PackedField(dut->wb_data_vec_o, 0, 64) == 50ULL,
             "lane 0 SUB result is 50");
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
  Vmosaic_cohort_alu dut;

  RunCohortAluSuite(&dut, &clk, &reporter);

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
