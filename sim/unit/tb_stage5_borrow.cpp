// ============================================================================
// tb_stage5_borrow.cpp — Cross-Hart Execution Resource Borrowing & Aggregation
// Ablation (I-066, V-066, I-078)
//
// Exercises `mosaic_hart_borrow`:
//   - Home-hart architectural identity preservation (`rob_idx`, `prd`, `macro_tag`)
//     across borrowed execution (`BORROW_H0_FROM_H1`)
//   - Safe `STOP_ADMIT -> DRAIN -> ACK -> PUBLISH` mode transitions
//   - Credit conservation (`h0_credits_o + in_flight == MAX_CREDITS`)
//   - Per-hart selective flush (`flush_valid_i`) without cross-hart corruption
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_hart_borrow.h"

namespace {

void Step(Vmosaic_hart_borrow* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_hart_borrow* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->target_mode_i = 0;
  dut->donor_h1_idle_i = 0;
  dut->flush_valid_i = 0;
  dut->h0_req_valid_i = 0;
  dut->h0_prefer_borrowed_i = 0;
  dut->h0_op_i = 0;
  dut->h0_rs1_i = 0;
  dut->h0_rs2_i = 0;
  dut->h0_rob_idx_i = 0;
  dut->h0_prd_i = 0;
  dut->h0_macro_tag_i = 0;
  dut->h1_req_valid_i = 0;
  dut->h1_op_i = 0;
  dut->h1_rs1_i = 0;
  dut->h1_rs2_i = 0;
  dut->h1_rob_idx_i = 0;
  dut->h1_prd_i = 0;
  dut->h1_macro_tag_i = 0;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n = 1;
  Step(dut, clk);
}

void RunBorrowSuite(Vmosaic_hart_borrow* dut,
                    mosaic::ClockDriver* clk,
                    mosaic::Reporter* rep) {
  Reset(dut, clk);

  rep->Check(dut->active_mode_o == 0, "reset starts in STATIC_PARTITION (0)");
  rep->Check(dut->h0_credits_o == 8 && dut->h1_credits_o == 8,
             "initial per-hart credits are 8 and 8");

  // 1. Request transition to BORROW_H0_FROM_H1 (mode 2) while H1 has an in-flight
  //    MUL (2-stage FU1 pipe) -> transition must wait for drain!
  dut->h1_req_valid_i = 1;
  dut->h1_op_i = 3;  // MUL
  dut->h1_rs1_i = 7;
  dut->h1_rs2_i = 9;
  dut->h1_rob_idx_i = 0x15;
  dut->h1_prd_i = 0x2A;
  dut->h1_macro_tag_i = 0x99;
  Step(dut, clk);
  dut->h1_req_valid_i = 0;

  // Request mode 2 while H1 pipe is busy
  dut->target_mode_i = 2;
  dut->donor_h1_idle_i = 1;
  Step(dut, clk);
  rep->Check(dut->active_mode_o != 2,
             "mode switch does not publish while donor pipe still draining");
  bool saw_h1_wb = false;
  if (dut->h1_wb_valid_o) {
    saw_h1_wb = true;
    rep->Check(dut->h1_wb_data_o == 63ULL && dut->h1_wb_rob_idx_o == 0x15,
               "draining H1 MUL retires to H1 home ROB with exact product");
  }

  // Step through drain -> ack -> publish
  for (int i = 0; i < 6; ++i) {
    Step(dut, clk);
    if (dut->h1_wb_valid_o) {
      saw_h1_wb = true;
      rep->Check(dut->h1_wb_data_o == 63ULL && dut->h1_wb_rob_idx_o == 0x15,
                 "draining H1 MUL retires to H1 home ROB with exact product");
    }
  }
  rep->Check(saw_h1_wb, "in-flight H1 op completed before mode switch finished");
  rep->Check(dut->active_mode_o == 2, "BORROW_H0_FROM_H1 mode (2) published after drain");
  rep->Check(dut->owner_gen_o == 2, "owner_gen_o increments from 1 to 2 on mode publish");

  // 2. Issue borrowed op from Hart 0 (`h0_prefer_borrowed_i = 1`) -> 2-stage FU1 pipe
  dut->h0_req_valid_i = 1;
  dut->h0_prefer_borrowed_i = 1;
  dut->h0_op_i = 0;  // ADD
  dut->h0_rs1_i = 0x1000ULL;
  dut->h0_rs2_i = 0x0234ULL;
  dut->h0_rob_idx_i = 0x33;
  dut->h0_prd_i = 0x44;
  dut->h0_macro_tag_i = 0x77;
  Step(dut, clk);  // enters fu1_s0
  dut->h0_req_valid_i = 0;
  Step(dut, clk);  // enters fu1_s1 (wb_valid_o == 1)

  rep->Check(dut->h0_wb_valid_o == 1, "borrowed ADD completes to H0 after 2-stage FU1 pipe");
  rep->Check(dut->h0_wb_from_borrowed_o == 1, "completion indicates borrowed lane");
  rep->Check(dut->h0_wb_rob_idx_o == 0x33 && dut->h0_wb_prd_o == 0x44 &&
                 dut->h0_wb_macro_tag_o == 0x77,
             "home hart ROB/PRD/macro identity preserved across borrowed execution");
  rep->Check(dut->h0_wb_data_o == 0x1234ULL, "borrowed ADD result matches");
  rep->Check(dut->h1_wb_valid_o == 0, "donor Hart 1 receives no spurious writeback");
  Step(dut, clk);  // drain fu1_s1

  // 3. Issue borrowed MUL from H0, then flush H0 (`flush_valid_i = 0b01`)
  //    and verify credits return to 8 without leaking!
  dut->h0_req_valid_i = 1;
  dut->h0_prefer_borrowed_i = 1;
  dut->h0_op_i = 3;  // MUL
  dut->h0_rs1_i = 12;
  dut->h0_rs2_i = 12;
  dut->h0_rob_idx_i = 0x11;
  dut->h0_prd_i = 0x22;
  Step(dut, clk);
  dut->h0_req_valid_i = 0;
  rep->Check(dut->h0_credits_o == 7, "credit consumed (8 -> 7) while borrowed MUL in flight");

  // Flush Hart 0
  dut->flush_valid_i = 0x1;
  Step(dut, clk);
  dut->flush_valid_i = 0;
  rep->Check(dut->h0_credits_o == 8, "H0 credit reclaimed immediately to 8 upon H0 flush");
  Step(dut, clk);
  rep->Check(dut->h0_wb_valid_o == 0, "flushed borrowed MUL produces no writeback");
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
  Vmosaic_hart_borrow dut;

  RunBorrowSuite(&dut, &clk, &reporter);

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
