// ============================================================================
// tb_v021_integer_csr_faults.cpp -- CASE=calibration.integer_csr_faults (V-021)
//
// Calibrates positive controls P01, P03, P04, P09, P10 and negative controls
// N01 (ALU add 1-bit flip), N02 (x0 write not ignored), N03 (LW/ADDW sign-
// extension dropped), N04 (CSR read/write bit flip), and N19 (FP sticky fflags
// not accumulated) against the real MosaicRV RTL datapath, CSR file, LSU
// endpoint, retire unit, FPU, and bring-up core.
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

void RunP01AndN01N02(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                     mosaic::Reporter* rep) {
  // 1. Standalone ALU check for P01 & N01 (ALU_ADD = 0)
  dut->alu_a_i  = 0x123456789ABCDEF0ULL;
  dut->alu_b_i  = 0x0EDCBA9876543210ULL;
  dut->alu_op_i = 0;  // ALU_ADD
  dut->eval();
  const uint64_t exp_add = 0x123456789ABCDEF0ULL + 0x0EDCBA9876543210ULL;
  rep->Check(dut->alu_result_o == exp_add,
             "N01: ALU_ADD result matches 64-bit reference without 1-bit flip");

  // 2. Standalone Retire x0 write-protection check for N02
  dut->ret_rob_valid_0_i  = 1;
  dut->ret_rob_ready_0_i  = 1;
  dut->ret_rob_exc_0_i    = 0;
  dut->ret_rob_ack_0_i    = 1;
  dut->ret_rob_pc_0_i     = kResetVector;
  dut->ret_rob_len_0_i    = 4;
  dut->ret_rob_insn_0_i   = EncAddi(0, 1, 99);
  dut->ret_pay_valid_0_i  = 1;
  dut->ret_pay_reg_we_0_i = 1;
  dut->ret_pay_rd_0_i     = 0;
  dut->ret_pay_value_0_i  = 0xDEADBEEFCAFEBABEULL;
  dut->eval();
  rep->Check(dut->ret_ev_valid_0_o == 1 && dut->ret_ev_reg_we_0_o == 0 &&
                 dut->ret_ev_value_0_o == 0ULL,
             "N02: retire unit suppresses x0 writeback (reg_we=0, value=0)");
  Tick(dut, cycle);
  ClearInputs(dut);

  // 3. Full bring-up core P01 program with ADD, ADDI, x0 writes, and tohost exit (P10)
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      {kResetVector + 0x00, EncAddi(1, 0, 100)},          // x1 = 100
      {kResetVector + 0x04, EncAddi(2, 0, 23)},           // x2 = 23
      {kResetVector + 0x08, EncAdd(3, 1, 2)},             // x3 = x1 + x2 = 123 (N01 target)
      {kResetVector + 0x0C, EncAddi(0, 3, 77)},           // x0 = attempt write 200 (N02 target)
      {kResetVector + 0x10, EncAdd(4, 0, 3)},             // x4 = x0 + x3 = 123
      {kResetVector + 0x14, EncLui(5, 0x00102)},          // x5 = 0x00102000 (TH_BASE)
      {kResetVector + 0x18, EncAddi(6, 0, 1)},            // x6 = 1
      {kResetVector + 0x1C, EncSd(6, 5, 0)},              // [TH_BASE] = 1 (P10 clean exit)
  };
  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, {}, &ref, &dut_ev);

  rep->Check(dut_ev.size() == ref.events.size() && dut_ev.size() == 8,
             "P01: simple ADD/ADDI program retired all 8 instructions");
  if (dut_ev.size() >= 5 && ref.events.size() >= 5) {
    rep->Check(dut_ev[2].has_rd && dut_ev[2].rd == 3 &&
                   dut_ev[2].rd_val == ref.events[2].rd_val,
               "N01: core ADD x3, x1, x2 retirement value matches oracle (123)");
    rep->Check(!dut_ev[3].has_rd && dut_ev[4].rd_val == 123ULL,
               "N02: core ADDI x0, x3, 77 suppresses x0 write in retirement event");
  }
  rep->Check(dut->tohost_written_o == 1 && dut->tohost_value_o == 1ULL,
             "P10: clean tohost exit wrote 1 to TEST_HARNESS_BASE");
}

void RunP03AndN03(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                  mosaic::Reporter* rep) {
  // 1. Standalone ALU_ADDW sign-extension check for N03
  dut->alu_a_i  = 0x000000007FFFFFFFULL;
  dut->alu_b_i  = 0x0000000000000001ULL;
  dut->alu_op_i = 10;  // ALU_ADDW
  dut->eval();
  rep->Check(dut->alu_result_o == 0xFFFFFFFF80000000ULL,
             "N03: ALU_ADDW sign-extends 32-bit negative sum into bits [63:32]");

  // 2. Standalone LSU signed word load check for N03 (ST_IDLE -> ST_REQ -> ST_WAIT -> ST_DONE)
  ClearInputs(dut);
  dut->lsu_direct_req_valid_i = 1;
  dut->lsu_direct_is_store_i  = 0;
  dut->lsu_direct_size_i      = 2;  // SZ_WORD
  dut->lsu_direct_unsigned_i  = 0;  // signed LW
  dut->lsu_direct_base_i      = kRamBase + 0x100;
  dut->lsu_direct_imm_i       = 0;
  dut->lsu_mem_req_ready_i    = 1;
  Tick(dut, cycle);  // ST_IDLE -> ST_REQ
  dut->lsu_direct_req_valid_i = 0;
  Tick(dut, cycle);  // ST_REQ -> ST_WAIT (mem_req_ready_i=1)
  dut->lsu_mem_rsp_valid_i    = 1;
  dut->lsu_mem_rsp_rdata_i    = 0x0000000080000005ULL;
  dut->lsu_mem_rsp_fault_i    = 0;
  Tick(dut, cycle);  // ST_WAIT -> ST_DONE
  dut->lsu_mem_rsp_valid_i    = 0;
  dut->eval();
  rep->Check(dut->lsu_rsp_valid_o == 1 &&
                 dut->lsu_rsp_data_o == 0xFFFFFFFF80000005ULL,
             "N03: LSU endpoint LW sign-extends bit 31 to bits [63:32]");
  Tick(dut, cycle);  // ST_DONE -> ST_IDLE
  ClearInputs(dut);

  // 3. Full bring-up core P03 program: LW/SW, LD/SD at aligned addresses + ADDW
  const uint64_t data_addr = kResetVector + 0x100;
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      {kResetVector + 0x00, EncLui(1, 0x80000)},          // x1 = 0xFFFFFFFF80000000
      {kResetVector + 0x04, EncSlli(1, 1, 32)},           // x1 = 0x8000000000000000
      {kResetVector + 0x08, EncAddi(2, 0, -5)},           // x2 = 0xFFFFFFFFFFFFFFFB
      {kResetVector + 0x0C, EncLui(10, 0x80000)},         // x10 = 0xFFFFFFFF80000000
      {kResetVector + 0x10, EncLui(11, 0x80000)},         // x11 = 0xFFFFFFFF80000000
      {kResetVector + 0x14, EncAddiw(3, 10, 9)},          // x3 = sext32(0x80000009)
      {kResetVector + 0x18, EncAddw(4, 11, 2)},           // x4 = sext32(0x80000000 - 5) = 0x7FFFFFFB
      // Use AUIPC to form data_addr = 0x80000100
      {kResetVector + 0x1C, EncAuipc(7, 0)},              // x7 = 0x8000001C
      {kResetVector + 0x20, EncAddi(7, 7, 0xE4)},         // x7 = 0x80000100
      {kResetVector + 0x24, EncSw(3, 7, 0)},              // SW [0x80000100] = 0x80000009
      {kResetVector + 0x28, EncLw(8, 7, 0)},              // LW x8 = 0xFFFFFFFF80000009 (N03 target)
      {kResetVector + 0x2C, EncSd(8, 7, 8)},              // SD [0x80000108] = 0xFFFFFFFF80000009
      {kResetVector + 0x30, EncLd(9, 7, 8)},              // LD x9 = 0xFFFFFFFF80000009
      {kResetVector + 0x34, EncLui(5, 0x00102)},          // x5 = TH_BASE
      {kResetVector + 0x38, EncAddi(6, 0, 1)},            // x6 = 1
      {kResetVector + 0x3C, EncSd(6, 5, 0)},              // [TH_BASE] = 1
  };
  (void)data_addr;
  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, {}, &ref, &dut_ev);

  rep->Check(dut_ev.size() == ref.events.size() && dut_ev.size() == 16,
             "P03: aligned LW/SW and LD/SD program retired all 16 instructions");
  if (dut_ev.size() >= 13 && ref.events.size() >= 13) {
    rep->Check(dut_ev[5].rd_val == 0xFFFFFFFF80000009ULL &&
                   dut_ev[5].rd_val == ref.events[5].rd_val,
               "N03: core ADDIW sign-extends negative 32-bit result to 64 bits");
    rep->Check(dut_ev[10].rd_val == 0xFFFFFFFF80000009ULL &&
                   dut_ev[10].rd_val == ref.events[10].rd_val,
               "N03: core LW sign-extends negative 32-bit word to 64 bits");
    rep->Check(dut_ev[12].rd_val == 0xFFFFFFFF80000009ULL &&
                   dut_ev[12].rd_val == ref.events[12].rd_val,
               "P03: core LD/SD round-trips full 64-bit value accurately");
  }
}

void RunP04AndN04(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                  mosaic::Reporter* rep) {
  // 1. Standalone CSR module check for P04 & N04
  ClearInputs(dut);
  dut->csr_addr_i  = kCsrMscratch;
  dut->csr_we_i    = 1;
  dut->csr_op_i    = 1;  // CSR_RW
  dut->csr_wdata_i = 0xA5A5F0F012345678ULL;
  Tick(dut, cycle);

  dut->csr_we_i    = 0;
  dut->csr_op_i    = 0;
  dut->csr_addr_i  = kCsrMscratch;
  dut->eval();
  rep->Check(dut->csr_rdata_o == 0xA5A5F0F012345678ULL &&
                 dut->csr_mscratch_o == 0xA5A5F0F012345678ULL,
             "N04: CSR mscratch CSRRW write and readback match without bit flip");

  // 2. Full bring-up core P04 program: CSRRW/CSRRS on mscratch & mstatus
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      {kResetVector + 0x00, EncAddi(1, 0, 0x124)},              // x1 = 0x124
      {kResetVector + 0x04, EncCsrrw(2, kCsrMscratch, 1)},      // x2 = old mscratch (0), mscratch = 0x124
      {kResetVector + 0x08, EncAddi(3, 0, 0x003)},              // x3 = 0x003
      {kResetVector + 0x0C, EncCsrrs(4, kCsrMscratch, 3)},      // x4 = 0x124 (N04 target), mscratch = 0x127
      {kResetVector + 0x10, EncCsrrs(7, kCsrMscratch, 0)},      // x7 = 0x127 (N04 target)
      {kResetVector + 0x14, EncAddi(8, 0, 8)},                  // x8 = MIE bit (1<<3)
      {kResetVector + 0x18, EncCsrrs(9, kCsrMstatus, 8)},       // enable mstatus.MIE
      {kResetVector + 0x1C, EncCsrrs(10, kCsrMstatus, 0)},      // read mstatus with MIE=1
      {kResetVector + 0x20, EncLui(5, 0x00102)},                // x5 = TH_BASE
      {kResetVector + 0x24, EncAddi(6, 0, 1)},                  // x6 = 1
      {kResetVector + 0x28, EncSd(6, 5, 0)},                    // [TH_BASE] = 1
  };
  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, {}, &ref, &dut_ev);

  rep->Check(dut_ev.size() == ref.events.size() && dut_ev.size() == 11,
             "P04: CSRRW/CSRRS program on mscratch/mstatus retired all 11 instructions");
  if (dut_ev.size() >= 8 && ref.events.size() >= 8) {
    rep->Check(dut_ev[3].rd_val == 0x124ULL &&
                   dut_ev[3].rd_val == ref.events[3].rd_val,
               "N04: core CSRRS on mscratch returned exact prior value 0x124");
    rep->Check(dut_ev[4].rd_val == 0x127ULL &&
                   dut_ev[4].rd_val == ref.events[4].rd_val,
               "N04: core CSRRS readback after bit-set returned exact value 0x127");
    rep->Check((dut_ev[7].rd_val & kMstatusMie) == kMstatusMie &&
                   (ref.events[7].rd_val & kMstatusMie) == kMstatusMie,
               "P04: core mstatus.MIE update matches reference oracle");
  }
}

void RunP09AndN19(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                  mosaic::Reporter* rep) {
  // 1. P09: Multi-op same-cycle retirement in mosaic_retire
  ClearInputs(dut);
  dut->ret_rob_valid_0_i  = 1;
  dut->ret_rob_ready_0_i  = 1;
  dut->ret_rob_exc_0_i    = 0;
  dut->ret_rob_ack_0_i    = 1;
  dut->ret_rob_pc_0_i     = kResetVector + 0x00;
  dut->ret_rob_len_0_i    = 4;
  dut->ret_rob_insn_0_i   = EncAddi(1, 0, 10);
  dut->ret_pay_valid_0_i  = 1;
  dut->ret_pay_reg_we_0_i = 1;
  dut->ret_pay_rd_0_i     = 1;
  dut->ret_pay_value_0_i  = 10;

  dut->ret_rob_valid_1_i  = 1;
  dut->ret_rob_ready_1_i  = 1;
  dut->ret_rob_exc_1_i    = 0;
  dut->ret_rob_ack_1_i    = 1;
  dut->ret_rob_pc_1_i     = kResetVector + 0x04;
  dut->ret_rob_len_1_i    = 4;
  dut->ret_rob_insn_1_i   = EncAddi(2, 0, 20);
  dut->ret_pay_valid_1_i  = 1;
  dut->ret_pay_reg_we_1_i = 1;
  dut->ret_pay_rd_1_i     = 2;
  dut->ret_pay_value_1_i  = 20;
  dut->eval();

  rep->Check(dut->ret_ev_valid_0_o == 1 && dut->ret_ev_valid_1_o == 1 &&
                 dut->ret_ev_pc_0_o == kResetVector + 0x00 &&
                 dut->ret_ev_pc_1_o == kResetVector + 0x04 &&
                 dut->ret_ev_value_0_o == 10ULL &&
                 dut->ret_ev_value_1_o == 20ULL,
             "P09: same-cycle 2-wide retirement preserves program order (slot 0 then slot 1)");
  Tick(dut, cycle);
  ClearInputs(dut);

  // 2. N19: Floating-point sticky fflags accumulation in mosaic_fpu
  dut->fpu_clear_fcsr_i = 1;
  Tick(dut, cycle);
  dut->fpu_clear_fcsr_i = 0;

  // Issue inexact single-precision fadd.s: 1.0f (0x3F800000) + 2^-25f (0x33000000)
  // NaN-boxed in 64-bit register: 0xFFFFFFFF3F800000 + 0xFFFFFFFF33000000
  dut->fpu_req_valid_i = 1;
  dut->fpu_req_op_i    = 0;  // FP_ADD
  dut->fpu_req_fmt_i   = 1;  // single-precision
  dut->fpu_req_rm_i    = 0;  // RNE
  dut->fpu_req_a_i     = 0xFFFFFFFF3F800000ULL;
  dut->fpu_req_b_i     = 0xFFFFFFFF33000000ULL;
  Tick(dut, cycle);
  dut->fpu_req_valid_i = 0;

  int wait_cycles = 0;
  while (!dut->fpu_res_valid_o && wait_cycles < 32) {
    Tick(dut, cycle);
    ++wait_cycles;
  }
  const uint8_t first_fflags = dut->fpu_res_fflags_o;
  const uint64_t first_data  = dut->fpu_res_data_o;
  Tick(dut, cycle);  // latch into fpu_sticky_fflags_o

  rep->Check((first_data & 0xFFFFFFFFULL) == 0x3F800000ULL &&
                 (first_fflags & 0x1U) == 0x1U,
             "N19: inexact fadd.s sets NX flag (fflags[0]=1)");

  // Issue exact single-precision fmul.s: 2.0f (0x40000000) * 3.0f (0x40400000) = 6.0f (0x40C00000)
  dut->fpu_req_valid_i = 1;
  dut->fpu_req_op_i    = 2;  // FP_MUL
  dut->fpu_req_fmt_i   = 1;  // single-precision
  dut->fpu_req_rm_i    = 0;  // RNE
  dut->fpu_req_a_i     = 0xFFFFFFFF40000000ULL;
  dut->fpu_req_b_i     = 0xFFFFFFFF40400000ULL;
  Tick(dut, cycle);
  dut->fpu_req_valid_i = 0;

  wait_cycles = 0;
  while (!dut->fpu_res_valid_o && wait_cycles < 32) {
    Tick(dut, cycle);
    ++wait_cycles;
  }
  const uint64_t second_data = dut->fpu_res_data_o;
  Tick(dut, cycle);

  rep->Check((second_data & 0xFFFFFFFFULL) == 0x40C00000ULL &&
                 (dut->fpu_sticky_fflags_o & 0x1U) == 0x1U,
             "N19: sticky fcsr.fflags preserves NX=1 across subsequent exact fmul.s");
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
    opts.case_id = "calibration.integer_csr_faults";
  }

  mosaic::Reporter rep(opts, Verilated::productName());
  auto dut = std::make_unique<Vmosaic_calibration_tb>();
  uint64_t cycle = 0;

  ResetAll(dut.get(), &cycle);
  RunP01AndN01N02(dut.get(), &cycle, &rep);
  RunP03AndN03(dut.get(), &cycle, &rep);
  RunP04AndN04(dut.get(), &cycle, &rep);
  RunP09AndN19(dut.get(), &cycle, &rep);

  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  char detail[128];
  std::snprintf(detail, sizeof(detail),
                "cycles=%llu checks=%d failures=%d",
                static_cast<unsigned long long>(cycle), rep.checks(),
                rep.failures());
  return rep.Finish(verdict, detail);
}
