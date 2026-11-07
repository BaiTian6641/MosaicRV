// ============================================================================
// tb_stage5_pod_net.cpp — Intra-Pod Hierarchical Switch Fabric & Hierarchy
// Ablation (I-072, I-079)
//
// Exercises `mosaic_pod_network`:
//   - Distance-aware hop count (`0` same slice, `1` sibling, `2` same pod,
//     `3` cross-pod uplink)
//   - Independent Virtual Channels (`REQ` VC0, `RESP` VC1, `CANCEL` VC2) so
//     `RESP` drains freely even when `REQ` is completely stalled (`req_sink_ready_i = 0`)
//   - Credit conservation across backpressure and `CANCEL` reclamation
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_pod_network.h"

namespace {

void Step(Vmosaic_pod_network* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void RunPodNetSuite(Vmosaic_pod_network* dut,
                    mosaic::ClockDriver* clk,
                    mosaic::Reporter* rep) {
  dut->rst_n = 0;
  dut->req_valid_i = 0;
  dut->req_src_slice_i = 0;
  dut->req_dst_slice_i = 0;
  dut->req_tag_i = 0;
  dut->req_payload_i = 0;
  dut->req_sink_ready_i = 1;
  dut->resp_valid_i = 0;
  dut->resp_src_slice_i = 0;
  dut->resp_dst_slice_i = 0;
  dut->resp_tag_i = 0;
  dut->resp_payload_i = 0;
  dut->resp_sink_ready_i = 1;
  dut->cancel_valid_i = 0;
  dut->cancel_tag_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  rep->Check(dut->req_credits_o == 4 && dut->resp_credits_o == 4,
             "initial REQ and RESP credits are 4");

  // 1. Sibling hop (`src=0, dst=1` -> hops=2) vs cross-pod hop (`src=0, dst=6` -> hops=4)
  dut->req_valid_i = 1;
  dut->req_src_slice_i = 0;
  dut->req_dst_slice_i = 1;
  dut->req_tag_i = 0x11;
  dut->req_payload_i = 0xABCD0001ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->req_out_valid_o == 1 && dut->req_out_hops_o == 2,
             "sibling slice packet takes 2 local-switch hops");
  rep->Check(dut->local_hops_count_o == 1 && dut->pod_uplink_count_o == 0,
             "sibling hop increments local_hops_count_o only");

  // Drain VC0
  Step(dut, clk);

  // Cross-pod hop (`src=0, dst=6` -> hops=4)
  dut->req_valid_i = 1;
  dut->req_src_slice_i = 0;
  dut->req_dst_slice_i = 6;
  dut->req_tag_i = 0x22;
  dut->req_payload_i = 0xABCD0002ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->req_out_valid_o == 1 && dut->req_out_hops_o == 4,
             "cross-pod packet takes 4 tree hops");
  rep->Check(dut->pod_uplink_count_o == 1,
             "cross-pod packet increments pod_uplink_count_o");
  Step(dut, clk);

  // 2. Deadlock freedom under REQ backpressure: stall REQ sink (`req_sink_ready_i = 0`),
  //    load a blocked REQ packet, and verify RESP VC1 still accepts and drains!
  dut->req_sink_ready_i = 0;
  dut->req_valid_i = 1;
  dut->req_src_slice_i = 2;
  dut->req_dst_slice_i = 3;
  dut->req_tag_i = 0x55;
  dut->req_payload_i = 0xDEAD5555ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->req_out_valid_o == 1 && dut->req_ready_o == 0,
             "REQ VC0 holds packet under downstream backpressure");

  // Inject and drain RESP VC1 while REQ VC0 is stalled!
  dut->resp_valid_i = 1;
  dut->resp_src_slice_i = 3;
  dut->resp_dst_slice_i = 2;
  dut->resp_tag_i = 0x77;
  dut->resp_payload_i = 0xCAFE7777ULL;
  rep->Check(dut->resp_ready_o == 1,
             "RESP VC1 remains ready even while REQ VC0 is stalled (no shared-VC deadlock)");
  Step(dut, clk);
  dut->resp_valid_i = 0;
  rep->Check(dut->resp_out_valid_o == 1 && dut->resp_out_payload_o == 0xCAFE7777ULL,
             "RESP VC1 delivers completion while REQ VC0 is stalled");
  Step(dut, clk);
  rep->Check(dut->resp_credits_o == 4, "RESP credit returned upon sink drain");

  // 3. Cancel stalled REQ packet via CANCEL VC2 (`cancel_valid_i = 1, cancel_tag_i = 0x55`)
  //    and verify REQ credit is reclaimed to 4 without leak!
  dut->cancel_valid_i = 1;
  dut->cancel_tag_i = 0x55;
  Step(dut, clk);
  dut->cancel_valid_i = 0;
  rep->Check(dut->req_out_valid_o == 0 && dut->req_credits_o == 4,
             "CANCEL VC2 aborts stalled REQ packet and restores full credit pool (4)");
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
  Vmosaic_pod_network dut;

  RunPodNetSuite(&dut, &clk, &reporter);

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
