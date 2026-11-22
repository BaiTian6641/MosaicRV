// ============================================================================
// tb_accel_port.cpp -- Unit verification for `rtl/soc/mosaic_accel_port.sv`
//
// Exercises:
//   1. Cold reset ownership & credit state
//   2. Valid dispatch + `EXTERNAL_ATOMICS` forwarding + `ext_cmd_ready_i` stall
//   3. Wrong-hart and stale-epoch command rejection (`cmd_reject_o`,
//      `reject_epoch_ctr_o++`) -- fails under `MOSAIC_ACCEL_MUTANT_STALE_EPOCH`
//   4. Max-credit backpressure, per-ticket retirement, simultaneous
//      dispatch+settle, and stale/duplicate `done_valid_i` underflow immunity
//      -- fails under `MOSAIC_ACCEL_MUTANT_CREDIT_LEAK`
//   5. Quiescent Cluster Reshape FSM
//      (`RS_IDLE -> RS_DRAIN -> RS_EXPORT -> RS_SCRUB -> RS_IMPORT -> RS_INSTALL -> RS_IDLE`):
//      blocks new commands during drain, refuses to leave `RS_DRAIN` while
//      `active_tickets_o != 0`, atomically installs new `owner_hart_o`,
//      incremented `owner_epoch_o`, `reshape_gen_o`, and `reshape_active_mask_o`
//   6. Coherent External DMA write translation (`OP_DMA_WRITE = 3`) to
//      `mosaic_coherence_dir.sv` port contract.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_accel_port.h"

namespace {

enum ReshapeState {
  RS_IDLE = 0,
  RS_DRAIN = 1,
  RS_EXPORT = 2,
  RS_SCRUB = 3,
  RS_IMPORT = 4,
  RS_INSTALL = 5
};

void Eval(Vmosaic_accel_port* dut) {
  dut->clk = 0;
  dut->eval();
}

void Step(Vmosaic_accel_port* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_accel_port* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->max_credits_i = 8;
  dut->cmd_valid_i = 0;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 0;
  dut->cmd_opcode_i = 0;
  dut->cmd_ext_amo_i = 0;
  dut->cmd_addr_i = 0;
  dut->cmd_arg_i = 0;
  dut->ext_cmd_ready_i = 1;
  dut->done_valid_i = 0;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = 0;
  dut->reshape_req_i = 0;
  dut->reshape_new_hart_i = 0;
  dut->reshape_target_mask_i = 0;
  dut->reshape_export_ack_i = 0;
  dut->reshape_scrub_ack_i = 0;
  dut->reshape_import_ack_i = 0;
  dut->dma_wr_valid_i = 0;
  dut->dma_wr_addr_i = 0;
  dut->dma_wr_data_i = 0;
  dut->dma_wr_wstrb_i = 0;
  dut->coh_req_ready_i = 1;
  dut->coh_resp_valid_i = 0;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n = 1;
  Step(dut, clk);
}

void RunAccelPortSuite(Vmosaic_accel_port* dut,
                       mosaic::ClockDriver* clk,
                       mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Cold state
  rep->Check(dut->owner_hart_o == 0 && dut->owner_epoch_o == 0 &&
                 dut->active_tickets_o == 0 && dut->reshape_state_o == RS_IDLE &&
                 dut->reshape_gen_o == 0,
             "reset initializes ownership, tickets, and reshape FSM");

  // 2. Dispatch with EXTERNAL_ATOMICS and ext_cmd_ready_i backpressure
  dut->max_credits_i = 4;
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 0;
  dut->cmd_opcode_i = 0x2A;
  dut->cmd_ext_amo_i = 1;
  dut->cmd_addr_i = 0x80001000ULL;
  dut->cmd_arg_i = 0x123456789ABCDEF0ULL;
  dut->ext_cmd_ready_i = 0;

  for (int i = 0; i < 3; ++i) {
    Eval(dut);
    rep->Check(dut->ext_cmd_valid_o == 1 && dut->ext_cmd_amo_o == 1 &&
                   dut->ext_cmd_opcode_o == 0x2A && dut->cmd_ready_o == 0 &&
                   dut->active_tickets_o == 0,
               "stalled ext command holds valid and forwards EXTERNAL_ATOMICS");
    Step(dut, clk);
  }

  dut->ext_cmd_ready_i = 1;
  Eval(dut);
  const uint8_t t0 = dut->ext_cmd_ticket_o;
  rep->Check(dut->ext_cmd_valid_o == 1 && dut->cmd_ready_o == 1,
             "command accepted when ext_cmd_ready_i rises");
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 1 && dut->cmd_accept_ctr_o == 1,
             "active_tickets_o == 1 after command dispatch");

  // 3. Wrong-hart and stale-epoch rejection (catches MOSAIC_ACCEL_MUTANT_STALE_EPOCH)
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 1;  // wrong hart
  dut->cmd_epoch_i = 0;
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 0 && dut->cmd_ready_o == 1,
             "wrong-hart command never fires ext_cmd_valid_o");
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->cmd_reject_o == 1 && dut->reject_epoch_ctr_o == 1 &&
                 dut->active_tickets_o == 1,
             "wrong-hart command raises cmd_reject_o and increments reject_epoch_ctr_o");

  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 1;  // wrong epoch
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 0,
             "stale/mismatched epoch command never fires ext_cmd_valid_o");
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->cmd_reject_o == 1 && dut->reject_epoch_ctr_o == 2 &&
                 dut->active_tickets_o == 1,
             "mismatched epoch command rejected with cmd_reject_o and counter");

  // 4. Max credits enforcement + ticket settle + stale completion immunity
  dut->max_credits_i = 3;
  uint8_t tickets[3] = {t0, 0, 0};
  for (int i = 1; i < 3; ++i) {
    dut->cmd_valid_i = 1;
    dut->cmd_hart_i = 0;
    dut->cmd_epoch_i = 0;
    dut->cmd_opcode_i = static_cast<uint8_t>(0x10 + i);
    dut->cmd_ext_amo_i = 0;
    Eval(dut);
    rep->Check(dut->ext_cmd_valid_o == 1 && dut->cmd_ready_o == 1,
               "dispatch within max_credits=3 succeeds");
    tickets[i] = dut->ext_cmd_ticket_o;
    Step(dut, clk);
  }
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 3, "active_tickets_o reaches max_credits=3");

  // 4th command while full -> backpressured, NOT rejected
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 0;
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 0 && dut->cmd_ready_o == 0,
             "credit-full command backpressured without dispatch");
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->cmd_reject_o == 0 && dut->reject_epoch_ctr_o == 2,
             "credit-full backpressure is not counted as epoch rejection");

  // Stale epoch completion -> ignored, no decrement
  dut->done_valid_i = 1;
  dut->done_epoch_i = 99;
  dut->done_ticket_i = tickets[0];
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 3 && dut->stale_done_ctr_o == 1,
             "stale-epoch done_valid_i ignored without leaking ticket");

  // Unused ticket slot -> ignored, no decrement
  dut->done_valid_i = 1;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = 7;
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 3 && dut->stale_done_ctr_o == 2,
             "unallocated ticket completion ignored");

  // Settle ticket 1 (catches MOSAIC_ACCEL_MUTANT_CREDIT_LEAK)
  dut->done_valid_i = 1;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = tickets[1];
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 2,
             "valid completion decrements active_tickets_o (3 -> 2)");

  // Simultaneous dispatch + settle keeps active_tickets_o == 2
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 0;
  dut->done_valid_i = 1;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = tickets[2];
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 1, "dispatch succeeds with 2/3 credits");
  const uint8_t t_sim = dut->ext_cmd_ticket_o;
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 2,
             "simultaneous dispatch+settle preserves exact active_tickets_o=2");

  // 5. Quiescent Cluster Reshape FSM with in-flight tickets
  dut->reshape_req_i = 1;
  dut->reshape_new_hart_i = 2;
  dut->reshape_target_mask_i = 0xB;
  Eval(dut);
  // Admission blocked immediately on reshape_req_i
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 0;
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 0, "reshape_req_i blocks new commands immediately");
  Step(dut, clk);
  dut->reshape_req_i = 0;
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->reshape_state_o == RS_DRAIN, "reshape FSM enters RS_DRAIN");

  // Even if export_ack is asserted early, FSM MUST stay in RS_DRAIN while active_tickets > 0
  dut->reshape_export_ack_i = 1;
  for (int i = 0; i < 3; ++i) {
    dut->cmd_valid_i = 1;
    dut->cmd_hart_i = 0;
    dut->cmd_epoch_i = 0;
    Eval(dut);
    rep->Check(dut->ext_cmd_valid_o == 0 && dut->cmd_ready_o == 0,
               "RS_DRAIN blocks new commands");
    Step(dut, clk);
    dut->cmd_valid_i = 0;
    Eval(dut);
    rep->Check(dut->reshape_state_o == RS_DRAIN && dut->active_tickets_o == 2,
               "RS_DRAIN refuses to advance while active_tickets_o != 0");
  }
  dut->reshape_export_ack_i = 0;

  // Settle remaining 2 tickets (tickets[0] and t_sim)
  dut->done_valid_i = 1;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = tickets[0];
  Step(dut, clk);
  dut->done_ticket_i = t_sim;
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 0, "all tickets drained to 0");

  // Verify no underflow if an extra done arrives at 0
  dut->done_valid_i = 1;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = t_sim;
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 0, "extra done at 0 never underflows");
  rep->Check(dut->reshape_state_o == RS_EXPORT && dut->reshape_export_req_o == 1,
             "RS_DRAIN advances to RS_EXPORT once active_tickets_o == 0");

  // Walk RS_EXPORT -> RS_SCRUB -> RS_IMPORT -> RS_INSTALL -> RS_IDLE
  dut->reshape_export_ack_i = 1;
  Step(dut, clk);
  dut->reshape_export_ack_i = 0;
  Eval(dut);
  rep->Check(dut->reshape_state_o == RS_SCRUB && dut->reshape_scrub_req_o == 1,
             "RS_EXPORT -> RS_SCRUB");

  dut->reshape_scrub_ack_i = 1;
  Step(dut, clk);
  dut->reshape_scrub_ack_i = 0;
  Eval(dut);
  rep->Check(dut->reshape_state_o == RS_IMPORT && dut->reshape_import_req_o == 1,
             "RS_SCRUB -> RS_IMPORT");

  dut->reshape_import_ack_i = 1;
  Step(dut, clk);
  dut->reshape_import_ack_i = 0;
  Eval(dut);
  rep->Check(dut->reshape_state_o == RS_INSTALL, "RS_IMPORT -> RS_INSTALL");
  // Owner not changed until RS_INSTALL clock edge completes
  rep->Check(dut->owner_hart_o == 0 && dut->owner_epoch_o == 0,
             "owner/epoch change occurs atomically at RS_INSTALL completion");

  Step(dut, clk);
  Eval(dut);
  rep->Check(dut->reshape_state_o == RS_IDLE && dut->reshape_done_o == 1 &&
                 dut->owner_hart_o == 2 && dut->owner_epoch_o == 1 &&
                 dut->reshape_gen_o == 1 && dut->reshape_active_mask_o == 0xB,
             "RS_INSTALL atomically installs hart=2, epoch=1, gen=1, mask=0xB");

  // Old owner/epoch command must be rejected now
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 0;
  dut->cmd_epoch_i = 0;
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 0, "old owner/epoch blocked after reshape");
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->cmd_reject_o == 1, "old owner/epoch rejected after reshape");

  // Late epoch-0 done ignored after reshape
  dut->done_valid_i = 1;
  dut->done_epoch_i = 0;
  dut->done_ticket_i = 0;
  const uint32_t stale_before = dut->stale_done_ctr_o;
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->stale_done_ctr_o == stale_before + 1 && dut->active_tickets_o == 0,
             "late pre-reshape completion ignored cleanly");

  // New owner Hart 2, Epoch 1 succeeds
  dut->cmd_valid_i = 1;
  dut->cmd_hart_i = 2;
  dut->cmd_epoch_i = 1;
  dut->cmd_opcode_i = 0x55;
  dut->cmd_ext_amo_i = 1;
  Eval(dut);
  rep->Check(dut->ext_cmd_valid_o == 1 && dut->ext_cmd_hart_o == 2 &&
                 dut->ext_cmd_epoch_o == 1 && dut->ext_cmd_amo_o == 1,
             "new owner hart=2 epoch=1 dispatches cleanly");
  const uint8_t t_new = dut->ext_cmd_ticket_o;
  Step(dut, clk);
  dut->cmd_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 1, "new epoch ticket allocated");
  dut->done_valid_i = 1;
  dut->done_epoch_i = 1;
  dut->done_ticket_i = t_new;
  Step(dut, clk);
  dut->done_valid_i = 0;
  Eval(dut);
  rep->Check(dut->active_tickets_o == 0, "new epoch ticket retired");

  // 6. Coherent External DMA Hook -> OP_DMA_WRITE (3)
  dut->dma_wr_valid_i = 1;
  dut->dma_wr_addr_i = 0x80001238ULL;
  dut->dma_wr_data_i = 0xABCD1234567890EFULL;
  dut->dma_wr_wstrb_i = 0xF0;
  dut->coh_req_ready_i = 0;
  Eval(dut);
  rep->Check(dut->coh_req_valid_o == 1 && dut->coh_req_op_o == 3 &&
                 dut->coh_req_addr_o == 0x80001238ULL &&
                 dut->coh_req_wdata_o == 0xABCD1234567890EFULL &&
                 dut->coh_req_wstrb_o == 0xF0 && dut->dma_wr_ready_o == 0,
             "DMA hook translates write to OP_DMA_WRITE=3 and respects coh_req_ready_i");
  Step(dut, clk);
  dut->coh_req_ready_i = 1;
  Eval(dut);
  rep->Check(dut->dma_wr_ready_o == 1, "DMA hook accepts when coh_req_ready_i == 1");
  Step(dut, clk);
  dut->dma_wr_valid_i = 0;
  dut->coh_resp_valid_i = 1;
  Eval(dut);
  rep->Check(dut->dma_wr_ctr_o == 1 && dut->dma_wr_ack_o == 1,
             "DMA write counter incremented and coh_resp_valid_i echoed to dma_wr_ack_o");
  Step(dut, clk);
  dut->coh_resp_valid_i = 0;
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
  Vmosaic_accel_port dut;

  RunAccelPortSuite(&dut, &clk, &reporter);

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
