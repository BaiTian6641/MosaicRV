// ============================================================================
// tb_stage5_coherence.cpp — Stage 5 Directory Coherence & P3 Multi-Hart (I-065,
// V-065, I-083, V-073)
//
// Exercises `mosaic_coherence_dir`:
//   - MSI/MESI single-writer / multi-reader invariants
//   - Transient invalidation & dirty writeback races (`COH_TR_INV`)
//   - Monotonic per-line version numbers across upgrades/writebacks
//   - Atomic RMW (`AMO_ADD`) serialization without torn intermediate reads
//   - External DMA write invalidation + LLB clean-copy invalidation hook
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_coherence_dir.h"

namespace {

void Step(Vmosaic_coherence_dir* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_coherence_dir* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->req_valid_i = 0;
  dut->req_hart_i = 0;
  dut->req_op_i = 0;
  dut->req_addr_i = 0;
  dut->req_wdata_i = 0;
  dut->req_wstrb_i = 0;
  dut->snoop_ack_i = 0;
  dut->snoop_wb_valid_i = 0;
  dut->snoop_wb_word_idx_i = 0;
  dut->snoop_wb_data_i = 0;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n = 1;
  Step(dut, clk);
}

void RunCoherenceSuite(Vmosaic_coherence_dir* dut,
                       mosaic::ClockDriver* clk,
                       mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Hart 0 GETS on line 0x1000 -> upgrades from I to S (sharers=01)
  dut->req_valid_i = 1;
  dut->req_hart_i = 0;
  dut->req_op_i = 0;  // GETS
  dut->req_addr_i = 0x1000ULL;
  dut->req_wstrb_i = 0xFF;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->resp_valid_o == 1, "h0 GETS cold completes in 1 cycle");
  rep->Check(dut->resp_state_o == 1, "h0 GETS cold enters Shared state (1)");
  rep->Check(dut->resp_sharers_o == 0x1, "h0 GETS cold sharers == 0x1");

  // 2. Hart 1 GETS on same line 0x1000 -> stays Shared (sharers=11)
  dut->req_valid_i = 1;
  dut->req_hart_i = 1;
  dut->req_op_i = 0;  // GETS
  dut->req_addr_i = 0x1000ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->resp_valid_o == 1, "h1 GETS shared completes");
  rep->Check(dut->resp_state_o == 1, "line remains in Shared state (1)");
  rep->Check(dut->resp_sharers_o == 0x3, "both harts are sharers (0x3)");

  // 3. Hart 0 GETM on shared line -> must enter transient invalidation state
  //    waiting for Hart 1 snoop_ack_i before completing write!
  dut->req_valid_i = 1;
  dut->req_hart_i = 0;
  dut->req_op_i = 1;  // GETM
  dut->req_addr_i = 0x1008ULL;
  dut->req_wdata_i = 0xCAFEBABE12345678ULL;
  dut->req_wstrb_i = 0xFF;
  Step(dut, clk);
  dut->req_valid_i = 0;

  rep->Check(dut->transient_busy_o == 1 && dut->snoop_inv_valid_o == 1,
             "GETM on shared line enters transient snoop invalidation");
  rep->Check(dut->snoop_inv_targets_o == 0x2,
             "snoop invalidation targets remote sharer Hart 1 (0x2)");
  rep->Check(dut->resp_valid_o == 0,
             "GETM does not complete before snoop_ack_i arrives");

  // Deliver snoop_ack_i from Hart 1
  dut->snoop_ack_i = 1;
  Step(dut, clk);
  dut->snoop_ack_i = 0;
  rep->Check(dut->resp_valid_o == 1, "GETM completes upon snoop_ack_i");
  rep->Check(dut->resp_state_o == 2 && dut->resp_dirty_o == 1,
             "line enters Modified dirty state (2)");
  rep->Check(dut->resp_sharers_o == 0x1 && dut->resp_owner_o == 0,
             "Hart 0 is sole Modified owner");
  const uint16_t ver_after_h0_getm = dut->resp_version_o;

  // 4. Hart 1 GETS on Hart 0's Modified line -> triggers transient dirty writeback
  //    from Hart 0 (`snoop_need_wb_o == 1`); Hart 1 must observe the dirty data!
  dut->req_valid_i = 1;
  dut->req_hart_i = 1;
  dut->req_op_i = 0;  // GETS
  dut->req_addr_i = 0x1008ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;

  rep->Check(dut->transient_busy_o == 1 && dut->snoop_need_wb_o == 1,
             "remote GETS on Modified line demands dirty writeback from owner");

  // Owner Hart 0 supplies dirty writeback word + snoop ack
  dut->snoop_wb_valid_i = 1;
  dut->snoop_wb_word_idx_i = 1;  // offset 0x08 -> word 1
  dut->snoop_wb_data_i = 0xDEADBEEF87654321ULL;
  dut->snoop_ack_i = 1;
  Step(dut, clk);
  dut->snoop_wb_valid_i = 0;
  dut->snoop_ack_i = 0;

  rep->Check(dut->resp_valid_o == 1, "Hart 1 GETS completes after owner writeback");
  rep->Check(dut->resp_rdata_o == 0xDEADBEEF87654321ULL,
             "Hart 1 observes freshly written-back dirty word (no stale read)");
  rep->Check(dut->resp_version_o > ver_after_h0_getm,
             "line version advances monotonically on dirty writeback");

  // 5. Atomic RMW (`AMO_ADD`) serialization across harts
  //    First upgrade Hart 0 to exclusive/modified via AMO_ADD (+0x10)
  dut->req_valid_i = 1;
  dut->req_hart_i = 0;
  dut->req_op_i = 2;  // AMO_ADD
  dut->req_addr_i = 0x1008ULL;
  dut->req_wdata_i = 0x10ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->transient_busy_o == 1, "AMO_ADD on shared line invalidates sharers first");
  dut->snoop_ack_i = 1;
  Step(dut, clk);
  dut->snoop_ack_i = 0;
  rep->Check(dut->resp_valid_o == 1, "AMO_ADD completes after invalidation ack");
  rep->Check(dut->resp_rdata_o == 0xDEADBEEF87654321ULL,
             "AMO_ADD returns pre-add old value");

  // Read back updated word from Hart 0
  dut->req_valid_i = 1;
  dut->req_hart_i = 0;
  dut->req_op_i = 0;  // GETS
  dut->req_addr_i = 0x1008ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->resp_valid_o == 1 &&
                 dut->resp_rdata_o == (0xDEADBEEF87654321ULL + 0x10ULL),
             "subsequent read observes atomic RMW post-add value");

  // 6. External DMA write (`REQ_DMA_WRITE = 3`) invalidates cached copies and
  //    pulses LLB clean-copy invalidation (`llb_inv_valid_o`)
  dut->req_valid_i = 1;
  dut->req_hart_i = 1;
  dut->req_op_i = 3;  // DMA_WRITE
  dut->req_addr_i = 0x1008ULL;
  dut->req_wdata_i = 0xABCDEF0123456789ULL;
  dut->req_wstrb_i = 0xFF;
  Step(dut, clk);
  dut->req_valid_i = 0;

  rep->Check(dut->transient_busy_o == 1,
             "DMA_WRITE on cached line triggers snoop invalidation");
  dut->snoop_ack_i = 1;
  Step(dut, clk);
  dut->snoop_ack_i = 0;
  rep->Check(dut->resp_valid_o == 1 && dut->llb_inv_valid_o == 1,
             "DMA_WRITE asserts llb_inv_valid_o and completes");
  rep->Check(dut->resp_sharers_o == 0 && dut->resp_dirty_o == 0,
             "DMA_WRITE clears all L1 sharers (0) and dirty state");

  // Subsequent Hart 0 GETS sees the DMA-written data
  dut->req_valid_i = 1;
  dut->req_hart_i = 0;
  dut->req_op_i = 0;  // GETS
  dut->req_addr_i = 0x1008ULL;
  Step(dut, clk);
  dut->req_valid_i = 0;
  rep->Check(dut->resp_valid_o == 1 &&
                 dut->resp_rdata_o == 0xABCDEF0123456789ULL,
             "Hart 0 GETS after DMA_WRITE observes new DMA payload");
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
  Vmosaic_coherence_dir dut;

  RunCoherenceSuite(&dut, &clk, &reporter);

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
