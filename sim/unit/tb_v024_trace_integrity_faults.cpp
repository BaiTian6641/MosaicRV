// ============================================================================
// tb_v024_trace_integrity_faults.cpp -- CASE=calibration.trace_integrity_faults (V-024)
//
// Calibrates trace-integrity verification against positive retirement streams
// (P01, P05, P09, P10) and negative controls:
//   N20: drop 1 commit event
//   N21: duplicate 1 store event
//   N22: swap adjacent same-hart events
//   N23: wrong hart_id
//   N24: truncate trace before final event
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_calibration_tb.h"
#include "calibration_common.h"

namespace {

using namespace mosaic_calib;

void RunTraceIntegrityChecks(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                             mosaic::Reporter* rep) {
  // 1. Run a multi-instruction + store + tohost program on u_core
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      {kResetVector + 0x00, EncAuipc(7, 0)},                    // 0: x7 = 0x80000000
      {kResetVector + 0x04, EncAddi(7, 7, 0x100)},              // 1: x7 = 0x80000100 (N23 target: seq==1)
      {kResetVector + 0x08, EncAddi(1, 0, 0x42)},               // 2: x1 = 0x42 (N20 target: seq==2)
      {kResetVector + 0x0C, EncSd(1, 7, 0)},                    // 3: SD [0x80000100] = 0x42 (N21 target: first store)
      {kResetVector + 0x10, EncLd(2, 7, 0)},                    // 4: LD x2 = [0x80000100] = 0x42
      {kResetVector + 0x14, EncLui(5, 0x00102)},                // 5: x5 = TH_BASE
      {kResetVector + 0x18, EncAddi(6, 0, 1)},                  // 6: x6 = 1
      {kResetVector + 0x1C, EncSd(6, 5, 0)},                    // 7: SD [TH_BASE] = 1 (N24 target: final event)
  };

  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, {}, &ref, &dut_ev);

  // Check N24 first: did the trace include the final tohost store event?
  bool has_final_tohost_event =
      !dut_ev.empty() && dut_ev.back().is_store &&
      dut_ev.back().store_addr == kTohostAddr &&
      dut_ev.back().store_data == 1ULL;
  rep->Check(has_final_tohost_event,
             "N24: retirement trace reaches final tohost completion event without truncation");

  // Check N21: no duplicate store event (count of stores to 0x80000100 must be 1,
  // and no two consecutive events may repeat the same store PC/seq)
  int ram_store_count = 0;
  bool duplicate_store_detected = false;
  for (size_t i = 0; i < dut_ev.size(); ++i) {
    if (dut_ev[i].is_store && dut_ev[i].store_addr == (kResetVector + 0x100)) {
      ++ram_store_count;
    }
    if (i > 0 && dut_ev[i].is_store && dut_ev[i - 1].is_store &&
        dut_ev[i].pc == dut_ev[i - 1].pc) {
      duplicate_store_detected = true;
    }
  }
  rep->Check(!duplicate_store_detected && ram_store_count == 1,
             "N21: retirement trace contains no duplicate store event");

  // Check N20: no dropped commit event (contiguous sequence numbers 0..N-1 and
  // total event count matches reference oracle when final event is present)
  bool seq_contiguous = (dut_ev.size() == ref.events.size());
  for (size_t i = 0; i < dut_ev.size(); ++i) {
    if (dut_ev[i].seq != uint64_t(i)) {
      seq_contiguous = false;
      break;
    }
  }
  rep->Check(seq_contiguous,
             "N20: retirement trace has contiguous seq numbers and no dropped commit event");

  // Check N23: every event on single-hart p0 has hart_id == 0
  bool all_hart0 = true;
  for (const auto& ev : dut_ev) {
    if (ev.hart_id != 0U) {
      all_hart0 = false;
      break;
    }
  }
  rep->Check(all_hart0,
             "N23: single-hart retirement trace events all carry valid hart_id == 0");

  // 2. Check N22: Same-hart dual-lane retirement in mosaic_retire preserves
  //    program order (slot 0 PC=0x80000020 followed by slot 1 PC=0x80000024)
  ClearInputs(dut);
  dut->ret_rob_valid_0_i  = 1;
  dut->ret_rob_ready_0_i  = 1;
  dut->ret_rob_exc_0_i    = 0;
  dut->ret_rob_ack_0_i    = 1;
  dut->ret_rob_pc_0_i     = kResetVector + 0x20;
  dut->ret_rob_len_0_i    = 4;
  dut->ret_rob_insn_0_i   = EncAddi(1, 0, 11);
  dut->ret_pay_valid_0_i  = 1;
  dut->ret_pay_reg_we_0_i = 1;
  dut->ret_pay_rd_0_i     = 1;
  dut->ret_pay_value_0_i  = 11;

  dut->ret_rob_valid_1_i  = 1;
  dut->ret_rob_ready_1_i  = 1;
  dut->ret_rob_exc_1_i    = 0;
  dut->ret_rob_ack_1_i    = 1;
  dut->ret_rob_pc_1_i     = kResetVector + 0x24;
  dut->ret_rob_len_1_i    = 4;
  dut->ret_rob_insn_1_i   = EncAddi(2, 0, 22);
  dut->ret_pay_valid_1_i  = 1;
  dut->ret_pay_reg_we_1_i = 1;
  dut->ret_pay_rd_1_i     = 2;
  dut->ret_pay_value_1_i  = 22;
  dut->eval();

  rep->Check(dut->ret_ev_valid_0_o == 1 && dut->ret_ev_valid_1_o == 1 &&
                 dut->ret_ev_pc_0_o == (kResetVector + 0x20) &&
                 dut->ret_ev_pc_1_o == (kResetVector + 0x24) &&
                 dut->ret_ev_rd_0_o == 1 && dut->ret_ev_rd_1_o == 2,
             "N22: adjacent same-hart retirement events preserve program order without swap");
  Tick(dut, cycle);
  ClearInputs(dut);
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  mosaic::Options opts;
  std::string err;
  if (!mosaic::Options::Parse(argc, argv, &opts, &err)) {
    std::fprintf(stderr, "ERROR: %s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  if (opts.case_id.empty()) {
    opts.case_id = "calibration.trace_integrity_faults";
  }

  mosaic::Reporter rep(opts, Verilated::productName());
  auto dut = std::make_unique<Vmosaic_calibration_tb>();
  uint64_t cycle = 0;

  ResetAll(dut.get(), &cycle);
  RunTraceIntegrityChecks(dut.get(), &cycle, &rep);

  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  char detail[128];
  std::snprintf(detail, sizeof(detail),
                "cycles=%llu checks=%d failures=%d",
                static_cast<unsigned long long>(cycle), rep.checks(),
                rep.failures());
  return rep.Finish(verdict, detail);
}
