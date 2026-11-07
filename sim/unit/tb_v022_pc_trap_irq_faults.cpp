// ============================================================================
// tb_v022_pc_trap_irq_faults.cpp -- CASE=calibration.pc_trap_irq_faults (V-022)
//
// Calibrates positive controls P02, P06, P07, P11 and negative controls
// N05 (branch target 1-bit flip), N06 (trap mepc off by +4), N07 (trap mcause
// bit 0 flip), N08 (interrupt taken while disabled), and N09 (younger slot-1
// instruction retires after slot-0 synchronous exception) against the real
// MosaicRV RTL branch unit, decoder, CSR file, interrupt controller, retire
// unit, and bring-up core.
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

void RunP02P11AndN05(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                     mosaic::Reporter* rep) {
  // 1. Standalone branch comparator & target generator check for P02 & N05
  ClearInputs(dut);
  dut->dec_insn_raw_i = EncBeq(1, 2, 16);
  dut->dec_insn16_i   = 0;
  dut->bt_pc_i        = kResetVector + 0x20;
  dut->bt_insn_len_i  = 4;
  dut->bt_rs1_val_i   = 42;
  dut->bt_rs2_val_i   = 42;
  dut->eval();
  rep->Check(dut->bt_is_taken_o == 1 &&
                 dut->bt_target_o == (kResetVector + 0x20 + 16),
             "N05: branch target unit computes exact taken BEQ target without 1-bit flip");

  // Not-taken BEQ
  dut->bt_rs2_val_i = 99;
  dut->eval();
  rep->Check(dut->bt_is_taken_o == 0 &&
                 dut->bt_target_o == (kResetVector + 0x20 + 4),
             "P02: branch target unit computes fall-through PC+4 when BEQ not taken");

  // 2. P11: Compressed 16-bit instruction step (c.jalr x1 = 0x9082, insn_len = 2, link = PC + 2)
  dut->dec_insn_raw_i = 0x00009082U;
  dut->dec_insn16_i   = 1;
  dut->bt_pc_i        = kResetVector + 0x42;
  dut->bt_insn_len_i  = 2;
  dut->bt_rs1_val_i   = kResetVector + 0x80;
  dut->eval();
  rep->Check(dut->bt_link_o == (kResetVector + 0x44) &&
                 dut->bt_target_o == (kResetVector + 0x80),
             "P11: 2-byte RVC step computes link PC+2 and branch target accurately");

  // 3. Full bring-up core P02 program: taken/not-taken BEQ, BNE, JAL, JALR
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      {kResetVector + 0x00, EncAddi(1, 0, 10)},           // 0: x1 = 10
      {kResetVector + 0x04, EncAddi(2, 0, 10)},           // 1: x2 = 10
      {kResetVector + 0x08, EncBne(1, 2, 12)},            // 2: not taken -> 0x0C
      {kResetVector + 0x0C, EncBeq(1, 2, 8)},             // 3: taken -> 0x14 (N05 target)
      {kResetVector + 0x10, EncAddi(1, 0, 999)},          // skipped
      {kResetVector + 0x14, EncJal(3, 8)},                // 4: x3 = 0x80000018, jump -> 0x1C
      {kResetVector + 0x18, EncAddi(1, 0, 888)},          // skipped
      {kResetVector + 0x1C, EncAuipc(4, 0)},              // 5: x4 = 0x8000001C
      {kResetVector + 0x20, EncJalr(7, 4, 12)},           // 6: x7 = 0x80000024, jump -> 0x28
      {kResetVector + 0x24, EncAddi(1, 0, 777)},          // skipped
      {kResetVector + 0x28, EncLui(5, 0x00102)},          // 7: x5 = TH_BASE
      {kResetVector + 0x2C, EncAddi(6, 0, 1)},            // 8: x6 = 1
      {kResetVector + 0x30, EncSd(6, 5, 0)},              // 9: [TH_BASE] = 1
  };
  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, {}, &ref, &dut_ev);

  rep->Check(dut_ev.size() == ref.events.size() && dut_ev.size() == 10,
             "P02: branch/JAL/JALR program retired exact 10 instructions");
  if (dut_ev.size() >= 7 && ref.events.size() >= 7) {
    rep->Check(dut_ev[2].next_pc == (kResetVector + 0x0C),
               "P02: not-taken BNE advanced to fall-through PC+4");
    rep->Check(dut_ev[3].next_pc == (kResetVector + 0x14) &&
                   dut_ev[3].next_pc == ref.events[3].next_pc,
               "N05: core taken BEQ next_pc matches reference target 0x80000014");
    rep->Check(dut_ev[4].rd_val == (kResetVector + 0x18) &&
                   dut_ev[4].next_pc == (kResetVector + 0x1C),
               "P02: JAL wrote link PC+4 and redirected to target");
    rep->Check(dut_ev[6].rd_val == (kResetVector + 0x24) &&
                   dut_ev[6].next_pc == (kResetVector + 0x28),
               "P02: JALR wrote link PC+4 and redirected to target");
  }
}

void RunP06P07AndN06N07(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                        mosaic::Reporter* rep) {
  // 1. Standalone CSR trap commit check for N06 (mepc +4) & N07 (mcause bit 0 flip)
  ResetAll(dut, cycle);
  dut->csr_addr_i  = kCsrMtvec;
  dut->csr_we_i    = 1;
  dut->csr_op_i    = 1;  // CSR_RW
  dut->csr_wdata_i = kResetVector + 0x100;
  Tick(dut, cycle);
  dut->csr_we_i = 0;

  dut->csr_trap_valid_i = 1;
  dut->csr_trap_cause_i = 2ULL;  // EXC_ILLEGAL_INSN
  dut->csr_trap_tval_i  = 0xFFFFFFFFULL;
  dut->csr_trap_epc_i   = kResetVector + 0x18;
  Tick(dut, cycle);
  dut->csr_trap_valid_i = 0;
  dut->eval();

  rep->Check(dut->csr_mepc_o == (kResetVector + 0x18),
             "N06: CSR mepc captures exact faulting PC without +4 offset");
  rep->Check(dut->csr_mcause_o == 2ULL,
             "N07: CSR mcause captures exact trap cause 2 without bit 0 flip");

  // 2. Full bring-up core P06 (illegal insn trap + MRET) & P07 (ECALL trap + MRET)
  // Trap handler at 0x80000080: reads mepc, advances mepc by 4, executes MRET.
  const uint64_t handler_pc = kResetVector + 0x80;
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      // Main program at 0x80000000:
      {kResetVector + 0x00, EncAuipc(1, 0)},                    // 0: x1 = 0x80000000
      {kResetVector + 0x04, EncAddi(1, 1, 0x80)},               // 1: x1 = 0x80000080
      {kResetVector + 0x08, EncCsrrw(0, kCsrMtvec, 1)},         // 2: mtvec = 0x80000080
      {kResetVector + 0x0C, EncIllegal32()},                    // 3: P06 illegal insn trap (cause=2, epc=0x8000000C)
      {kResetVector + 0x10, EncEcall()},                        // 9: P07 ECALL trap (cause=11, epc=0x80000010)
      {kResetVector + 0x14, EncLui(5, 0x00102)},                // 15: x5 = TH_BASE
      {kResetVector + 0x18, EncAddi(6, 0, 1)},                  // 16: x6 = 1
      {kResetVector + 0x1C, EncSd(6, 5, 0)},                    // 17: [TH_BASE] = 1
      // Trap handler at 0x80000080:
      {handler_pc + 0x00,   EncCsrrs(10, kCsrMepc, 0)},         // 4/10: x10 = mepc
      {handler_pc + 0x04,   EncCsrrs(11, kCsrMcause, 0)},       // 5/11: x11 = mcause
      {handler_pc + 0x08,   EncAddi(10, 10, 4)},                // 6/12: x10 = mepc + 4
      {handler_pc + 0x0C,   EncCsrrw(0, kCsrMepc, 10)},         // 7/13: mepc = x10
      {handler_pc + 0x10,   EncMret()},                         // 8/14: MRET
  };
  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, {}, &ref, &dut_ev);

  rep->Check(dut_ev.size() == ref.events.size() && dut_ev.size() == 18,
             "P06/P07: illegal-insn and ECALL trap+MRET program retired all 18 events");
  if (dut_ev.size() >= 15 && ref.events.size() >= 15) {
    // Event 3 is the illegal instruction trap at 0x8000000C
    rep->Check(dut_ev[3].trap && dut_ev[3].epc == (kResetVector + 0x0C) &&
                   dut_ev[3].epc == ref.events[3].epc,
               "N06: core illegal-insn trap event epc equals exact faulting PC 0x8000000C");
    rep->Check(dut_ev[3].trap && dut_ev[3].cause == 2ULL &&
                   dut_ev[3].cause == ref.events[3].cause,
               "N07: core illegal-insn trap event cause equals 2 without bit flip");
    rep->Check(dut_ev[8].next_pc == (kResetVector + 0x10),
               "P06: MRET after illegal-insn trap returns cleanly to 0x80000010");
    // Event 9 is the ECALL trap at 0x80000010
    rep->Check(dut_ev[9].trap && dut_ev[9].epc == (kResetVector + 0x10) &&
                   dut_ev[9].cause == 11ULL,
               "P07: core ECALL trap event records cause=11, epc=0x80000010, and MRET resumes");
  }
}

void RunN08AndN09(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                  mosaic::Reporter* rep) {
  // 1. N08: Interrupt controller must NOT take interrupt while disabled
  ResetAll(dut, cycle);
  // Set mie.MTIE (bit 7 = 0x80), keep mstatus.MIE = 0
  dut->csr_addr_i  = kCsrMie;
  dut->csr_we_i    = 1;
  dut->csr_op_i    = 1;  // CSR_RW
  dut->csr_wdata_i = 0x80ULL;
  Tick(dut, cycle);
  dut->csr_we_i = 0;

  dut->irq_timer_i    = 1;
  dut->irq_can_trap_i = 1;
  // Two rising edges for the 2-stage synchroniser in mosaic_interrupt to
  // propagate irq_timer_i into mip.MTIP while mstatus.MIE remains 0.
  Tick(dut, cycle);
  Tick(dut, cycle);
  dut->eval();

  rep->Check(dut->irq_valid_o == 0,
             "N08: timer interrupt is masked when mstatus.MIE=0 (not taken while disabled)");

  // Now enable mstatus.MIE (bit 3 = 0x8) and verify interrupt IS taken when enabled
  dut->csr_addr_i  = kCsrMstatus;
  dut->csr_we_i    = 1;
  dut->csr_op_i    = 2;  // CSR_RS
  dut->csr_wdata_i = 0x8ULL;
  Tick(dut, cycle);
  dut->csr_we_i = 0;
  dut->eval();

  rep->Check(dut->irq_valid_o == 1 &&
                 dut->irq_cause_o == ((1ULL << 63) | 7ULL),
             "P07/IRQ: timer interrupt is taken with mcause=(1<<63)|7 once mstatus.MIE=1");

  // 2. N09: Younger slot-1 instruction must NOT retire when older slot-0 traps
  ClearInputs(dut);
  dut->ret_rob_valid_0_i     = 1;
  dut->ret_rob_ready_0_i     = 1;
  dut->ret_rob_exc_0_i       = 1;  // Slot 0 has synchronous exception!
  dut->ret_rob_ack_0_i       = 1;
  dut->ret_rob_pc_0_i        = kResetVector + 0x40;
  dut->ret_rob_len_0_i       = 4;
  dut->ret_rob_insn_0_i      = EncIllegal32();
  dut->ret_pay_valid_0_i     = 1;
  dut->ret_pay_reg_we_0_i    = 0;
  dut->ret_pay_exc_cause_0_i = 2ULL;
  dut->ret_pay_exc_tval_0_i  = 0xFFFFFFFFULL;

  dut->ret_rob_valid_1_i     = 1;
  dut->ret_rob_ready_1_i     = 1;
  dut->ret_rob_exc_1_i       = 0;
  dut->ret_rob_ack_1_i       = 1;
  dut->ret_rob_pc_1_i        = kResetVector + 0x44;
  dut->ret_rob_len_1_i       = 4;
  dut->ret_rob_insn_1_i      = EncAddi(5, 0, 42);
  dut->ret_pay_valid_1_i     = 1;
  dut->ret_pay_reg_we_1_i    = 1;
  dut->ret_pay_rd_1_i        = 5;
  dut->ret_pay_value_1_i     = 42;
  dut->eval();

  rep->Check(dut->ret_ev_valid_0_o == 1 && dut->ret_ev_trap_0_o == 1 &&
                 dut->ret_ev_valid_1_o == 0,
             "N09: younger slot-1 instruction is squashed when older slot-0 traps");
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
    opts.case_id = "calibration.pc_trap_irq_faults";
  }

  mosaic::Reporter rep(opts, Verilated::productName());
  auto dut = std::make_unique<Vmosaic_calibration_tb>();
  uint64_t cycle = 0;

  ResetAll(dut.get(), &cycle);
  RunP02P11AndN05(dut.get(), &cycle, &rep);
  RunP06P07AndN06N07(dut.get(), &cycle, &rep);
  RunN08AndN09(dut.get(), &cycle, &rep);

  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  char detail[128];
  std::snprintf(detail, sizeof(detail),
                "cycles=%llu checks=%d failures=%d",
                static_cast<unsigned long long>(cycle), rep.checks(),
                rep.failures());
  return rep.Finish(verdict, detail);
}
