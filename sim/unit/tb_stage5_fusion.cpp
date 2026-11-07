// ============================================================================
// tb_stage5_fusion.cpp — Collective Frontend / Core Fusion & Final System Gates
// (I-075, V-072, I-084, I-085, I-086, V-075, V-076, V-078, V-079, V-080)
//
// Exercises `mosaic_core_fusion`:
//   - Rejection of unsafe/spontaneous fusion when software cooperative ack
//     (`sw_coop_ack_i`) is absent or ASIDs mismatch
//   - Clean quiescent transition (`SPLIT -> QUIESCE_FUSE -> FUSED`) doubling
//     effective issue width (`2 -> 4`)
//   - Explicit accounting of reconfiguration cost (`reconfig_cost_cycles_o`),
//     remote operand movement cost (`remote_op_cost_cycles_o`), and ROB
//     inefficiency (`rob_ineff_cycles_o`)
//   - Fault/interrupt recovery (`FUSED -> QUIESCE_SPLIT -> SPLIT`) draining
//     all outstanding obligations (`remaining_obligations_o == 0`) and
//     restoring independent per-hart PCs
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_core_fusion.h"

namespace {

void Step(Vmosaic_core_fusion* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_core_fusion* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->fuse_req_i = 0;
  dut->split_req_i = 0;
  dut->sw_coop_ack_i = 0;
  dut->h0_inflight_busy_i = 0;
  dut->h1_inflight_busy_i = 0;
  dut->pending_obligations_i = 0;
  dut->h0_pc_i = 0x80001000ULL;
  dut->h1_pc_i = 0x80002000ULL;
  dut->h0_asid_i = 0x0010;
  dut->h1_asid_i = 0x0010;
  dut->step_valid_i = 0;
  dut->step_uops_i = 0;
  dut->step_remote_op_i = 0;
  dut->fault_or_irq_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);
}

void RunFusionSuite(Vmosaic_core_fusion* dut,
                    mosaic::ClockDriver* clk,
                    mosaic::Reporter* rep) {
  Reset(dut, clk);

  rep->Check(dut->fused_active_o == 0 && dut->effective_width_o == 2,
             "starts in independent SPLIT mode with baseline width 2");

  // 1. Attempt FUSE without software cooperative barrier ack (`sw_coop_ack_i = 0`)
  //    or with mismatched ASID -> must be rejected (`protocol_reject_o == 1`)!
  dut->fuse_req_i = 1;
  dut->sw_coop_ack_i = 0;
  Step(dut, clk);
  dut->fuse_req_i = 0;
  rep->Check(dut->protocol_reject_o == 1 && dut->fused_active_o == 0,
             "fuse request without sw_coop_ack_i is rejected");

  dut->fuse_req_i = 1;
  dut->sw_coop_ack_i = 1;
  dut->h1_asid_i = 0x0099;  // mismatched ASID
  Step(dut, clk);
  dut->fuse_req_i = 0;
  rep->Check(dut->protocol_reject_o == 1 && dut->fused_active_o == 0,
             "fuse request with mismatched ASID is rejected");

  // 2. Legal cooperative FUSE request with matching ASID -> drains H0/H1 and
  //    enters FUSED mode (`effective_width_o == 4`)
  dut->h1_asid_i = 0x0010;
  dut->h0_inflight_busy_i = 1;
  dut->fuse_req_i = 1;
  dut->sw_coop_ack_i = 1;
  Step(dut, clk);
  dut->fuse_req_i = 0;
  rep->Check(dut->fusion_state_o == 1 && dut->fused_active_o == 0,
             "enters QUIESCE_FUSE (1) while waiting for H0 in-flight ops to drain");

  dut->h0_inflight_busy_i = 0;
  for (int i = 0; i < 5; ++i) Step(dut, clk);
  rep->Check(dut->fused_active_o == 1 && dut->effective_width_o == 4,
             "transitions to FUSED mode with doubled effective width (4)");
  rep->Check(dut->reconfig_cost_cycles_o >= 4,
             "reconfiguration overhead cycles accounted during quiescent transition");

  // 3. Execute steps in FUSED mode with remote operands and sub-full width
  dut->pending_obligations_i = 3;
  dut->step_valid_i = 1;
  dut->step_uops_i = 4;
  dut->step_remote_op_i = 1;
  Step(dut, clk);
  dut->step_uops_i = 2;  // under-utilized fused ROB slot
  dut->step_remote_op_i = 0;
  Step(dut, clk);
  dut->step_valid_i = 0;

  rep->Check(dut->retired_ops_o == 6, "retired 6 fused ops across 2 cycles");
  rep->Check(dut->remote_op_cost_cycles_o == 1 && dut->rob_ineff_cycles_o == 1,
             "remote operand cost and ROB inefficiency cycles tracked accurately");

  // 4. Inject synchronous fault/IRQ in FUSED mode -> must drain all 3 pending
  //    obligations before returning to SPLIT mode!
  dut->fault_or_irq_i = 1;
  Step(dut, clk);
  dut->fault_or_irq_i = 0;
  rep->Check(dut->fusion_state_o == 4 && dut->remaining_obligations_o == 3,
             "fault in FUSED mode enters FS_SPLIT_DRAIN (4) to drain 3 obligations");

  for (int i = 0; i < 8; ++i) Step(dut, clk);
  rep->Check(dut->fused_active_o == 0 && dut->fusion_state_o == 0,
             "returns to independent SPLIT mode after obligations and reconfig drain");
  rep->Check(dut->remaining_obligations_o == 0,
             "all outstanding obligations drained before SPLIT completion");
  rep->Check(dut->h0_saved_pc_o == 0x80001018ULL && dut->h1_saved_pc_o == 0x80002000ULL,
             "both harts preserve recoverable architectural PCs across FUSE/SPLIT");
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
  Vmosaic_core_fusion dut;

  RunFusionSuite(&dut, &clk, &reporter);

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
