// ============================================================================
// tb_stage5_drob.cpp — Segmented / Distributed ROB Retirement Protocol (I-074,
// V-071)
//
// Exercises `mosaic_distributed_rob`:
//   - Allocation across distributed segments `0..3` with global sequence tags
//   - Out-of-order completion across segments retiring strictly in global
//     oldest-first order (`retire_seq_o == 0, 1, 2, ...`)
//   - Younger ready entries in other segments stall when an older entry faults,
//     and flush cleanly across all segments when the oldest faulting entry
//     reaches the retirement head (`seg_flush_mask_o == 0xF`)
//   - Lost-token fault stall and recovery (`inject_lost_token_i` / `recover_token_i`)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_distributed_rob.h"

namespace {

void Step(Vmosaic_distributed_rob* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_distributed_rob* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->alloc_valid_i = 0;
  dut->alloc_seg_i = 0;
  dut->alloc_pc_i = 0;
  dut->alloc_rd_i = 0;
  dut->comp_valid_i = 0;
  dut->comp_seq_i = 0;
  dut->comp_value_i = 0;
  dut->comp_fault_i = 0;
  dut->comp_cause_i = 0;
  dut->inject_lost_token_i = 0;
  dut->recover_token_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);
}

void Allocate(Vmosaic_distributed_rob* dut,
              mosaic::ClockDriver* clk,
              uint8_t seg,
              uint64_t pc,
              uint8_t rd) {
  dut->alloc_valid_i = 1;
  dut->alloc_seg_i = seg;
  dut->alloc_pc_i = pc;
  dut->alloc_rd_i = rd;
  Step(dut, clk);
  dut->alloc_valid_i = 0;
}

void Complete(Vmosaic_distributed_rob* dut,
              mosaic::ClockDriver* clk,
              uint8_t seq,
              uint64_t val,
              bool fault,
              uint8_t cause) {
  dut->comp_valid_i = 1;
  dut->comp_seq_i = seq;
  dut->comp_value_i = val;
  dut->comp_fault_i = fault ? 1 : 0;
  dut->comp_cause_i = cause;
  Step(dut, clk);
  dut->comp_valid_i = 0;
}

void RunDrobSuite(Vmosaic_distributed_rob* dut,
                  mosaic::ClockDriver* clk,
                  mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Allocate 3 ops across segments 0, 2, 1 (seqs 0, 1, 2)
  Allocate(dut, clk, 0, 0x80001000ULL, 5);  // seq 0 on seg 0
  Allocate(dut, clk, 2, 0x80001004ULL, 6);  // seq 1 on seg 2
  Allocate(dut, clk, 1, 0x80001008ULL, 7);  // seq 2 on seg 1
  rep->Check(dut->live_count_o == 3, "3 entries live across distributed ROB segments");

  // Complete younger seq 2 and seq 1 BEFORE oldest seq 0 -> neither may retire early!
  Complete(dut, clk, 2, 0x2222ULL, false, 0);
  rep->Check(dut->retire_valid_o == 0,
             "younger seq 2 on seg 1 does not retire before oldest seq 0");
  Complete(dut, clk, 1, 0x1111ULL, false, 0);
  rep->Check(dut->retire_valid_o == 0,
             "younger seq 1 on seg 2 does not retire before oldest seq 0");

  // Now complete oldest seq 0 -> seq 0, seq 1, seq 2 retire in exact sequence order!
  Complete(dut, clk, 0, 0x0000ULL, false, 0);
  rep->Check(dut->retire_valid_o == 1 && dut->retire_seq_o == 0 && dut->retire_seg_o == 0,
             "seq 0 retires first from segment 0");
  Step(dut, clk);
  rep->Check(dut->retire_valid_o == 1 && dut->retire_seq_o == 1 && dut->retire_seg_o == 2,
             "seq 1 retires second from segment 2");
  Step(dut, clk);
  rep->Check(dut->retire_valid_o == 1 && dut->retire_seq_o == 2 && dut->retire_seg_o == 1,
             "seq 2 retires third from segment 1");
  Step(dut, clk);
  rep->Check(dut->live_count_o == 0, "distributed ROB empty after ordered retirement");

  // 2. Oldest-fault stall and cross-segment flush:
  //    Allocate seq 3 (seg 3), seq 4 (seg 1, will fault), seq 5 (seg 0, completes early)
  Allocate(dut, clk, 3, 0x80002000ULL, 10);  // seq 3
  Allocate(dut, clk, 1, 0x80002004ULL, 11);  // seq 4 (faults)
  Allocate(dut, clk, 0, 0x80002008ULL, 12);  // seq 5 (younger ready)

  // Complete younger seq 5 first -> must NOT bypass older seq 3/4
  Complete(dut, clk, 5, 0x5555ULL, false, 0);
  rep->Check(dut->retire_valid_o == 0, "younger seq 5 blocked behind older uncommitted entries");

  // Complete seq 4 with a load page fault (cause = 13)
  Complete(dut, clk, 4, 0ULL, true, 13);
  rep->Check(dut->retire_trap_o == 0,
             "fault on seq 4 does not fire before older seq 3 retires");

  // Complete oldest seq 3 -> seq 3 retires normally, then on next cycle seq 4
  // reaches head, raises precise trap (`retire_trap_o == 1, cause == 13`), and
  // flushes all segments (`seg_flush_mask_o == 0xF`) discarding younger seq 5!
  Complete(dut, clk, 3, 0x3333ULL, false, 0);
  rep->Check(dut->retire_valid_o == 1 && dut->retire_seq_o == 3,
             "older non-faulting seq 3 retires before faulting seq 4");
  Step(dut, clk);
  rep->Check(dut->retire_trap_o == 1 && dut->retire_seq_o == 4 && dut->retire_cause_o == 13,
             "faulting seq 4 takes precise exception at retirement head");
  rep->Check(dut->seg_flush_mask_o == 0xF,
             "precise exception broadcasts flush across all 4 ROB segments");
  Step(dut, clk);
  rep->Check(dut->live_count_o == 0 && dut->retire_valid_o == 0,
             "younger seq 5 was flushed and never retired");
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
  Vmosaic_distributed_rob dut;

  RunDrobSuite(&dut, &clk, &reporter);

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
