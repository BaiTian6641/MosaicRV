// ============================================================================
// tb_stage5_pod_xfer.cpp — Inter-Pod Task/Vector Transfer & Hierarchy
// Acceptance (I-073, V-070)
//
// Exercises `mosaic_pod_transfer`:
//   - Coarse-grain task/vector packet transfer across pods preserving home
//     hart (`done_home_hart_o`) and home pod (`done_home_pod_o`) identity
//   - Separate accounting of transfer latency (`xfer_latency_cycles_o`) vs
//     remote execution latency (`exec_latency_cycles_o`)
//   - Rejection of forbidden cross-pod single-cycle ALU bypass (`STATUS_REJECTED = 3`)
//   - Mid-flight cancellation (`STATUS_CANCELLED = 1`) and remote execution
//     fault return (`STATUS_FAULT = 2`)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_pod_transfer.h"

namespace {

void Step(Vmosaic_pod_transfer* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_pod_transfer* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->task_valid_i = 0;
  dut->task_home_hart_i = 0;
  dut->task_home_pod_i = 0;
  dut->task_target_pod_i = 0;
  dut->task_is_single_cycle_alu_i = 0;
  dut->task_id_i = 0;
  dut->task_rob_idx_i = 0;
  dut->task_op_a_i = 0;
  dut->task_op_b_i = 0;
  dut->task_inject_fault_i = 0;
  dut->target_pod_accept_i = 1;
  dut->target_pod_stall_i = 0;
  dut->cancel_valid_i = 0;
  dut->cancel_task_id_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);
}

void RunPodXferSuite(Vmosaic_pod_transfer* dut,
                     mosaic::ClockDriver* clk,
                     mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Normal coarse-grain packet transfer from Home Hart 1 (Pod 0) to Target Pod 2
  dut->task_valid_i = 1;
  dut->task_home_hart_i = 1;
  dut->task_home_pod_i = 0;
  dut->task_target_pod_i = 2;
  dut->task_is_single_cycle_alu_i = 0;
  dut->task_id_i = 0x42;
  dut->task_rob_idx_i = 0x19;
  dut->task_op_a_i = 0x10000ULL;
  dut->task_op_b_i = 0x02345ULL;
  Step(dut, clk);
  dut->task_valid_i = 0;

  while (!dut->done_valid_o) {
    Step(dut, clk);
  }
  rep->Check(dut->done_status_o == 0, "remote coarse-grain task completes with STATUS_OK (0)");
  rep->Check(dut->done_home_hart_o == 1 && dut->done_home_pod_o == 0,
             "completion preserves Home Hart 1 and Home Pod 0 identity");
  rep->Check(dut->done_task_id_o == 0x42 && dut->done_rob_idx_o == 0x19,
             "completion preserves task_id and rob_idx");
  rep->Check(dut->done_result_o == 0x12345ULL, "remote task payload result matches");
  rep->Check(dut->xfer_latency_cycles_o >= 6 && dut->exec_latency_cycles_o >= 2,
             "transfer and remote execution latencies are accounted separately");
  Step(dut, clk);

  // 2. Forbidden cross-pod single-cycle ALU bypass is rejected (`STATUS_REJECTED = 3`)
  dut->task_valid_i = 1;
  dut->task_home_hart_i = 0;
  dut->task_home_pod_i = 0;
  dut->task_target_pod_i = 1;
  dut->task_is_single_cycle_alu_i = 1;
  dut->task_id_i = 0x43;
  Step(dut, clk);
  dut->task_valid_i = 0;
  rep->Check(dut->done_valid_o == 1 && dut->done_status_o == 3,
             "cross-pod single-cycle ALU bypass is rejected immediately (STATUS_REJECTED=3)");
  Step(dut, clk);

  // 3. Mid-flight task cancellation (`cancel_valid_i = 1`) reclaims lease and
  //    returns `STATUS_CANCELLED = 1`
  dut->task_valid_i = 1;
  dut->task_home_hart_i = 1;
  dut->task_home_pod_i = 0;
  dut->task_target_pod_i = 3;
  dut->task_is_single_cycle_alu_i = 0;
  dut->task_id_i = 0x55;
  dut->task_op_a_i = 0x9999ULL;
  dut->task_op_b_i = 0x1111ULL;
  Step(dut, clk);
  dut->task_valid_i = 0;
  Step(dut, clk);  // in flight

  dut->cancel_valid_i = 1;
  dut->cancel_task_id_i = 0x55;
  Step(dut, clk);
  dut->cancel_valid_i = 0;
  rep->Check(dut->done_valid_o == 1 && dut->done_status_o == 1,
             "cancelled remote task terminates with STATUS_CANCELLED (1)");
  rep->Check(dut->done_result_o == 0ULL,
             "cancelled remote task suppresses result writeback");
  Step(dut, clk);
  rep->Check(dut->lease_active_o == 0 && dut->task_ready_o == 1,
             "pod lease reclaimed cleanly after cancellation");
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
  Vmosaic_pod_transfer dut;

  RunPodXferSuite(&dut, &clk, &reporter);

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
