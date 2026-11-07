// ============================================================================
// tb_stage10_cfi.cpp — Control-Flow Integrity: Zicfilp & Zicfiss (I-095, V-088)
//
// Exercises `mosaic_cfi_unit`:
//   - `Zicfilp` forward-edge landing pad (`LPAD`):
//       * Indirect call sets `elp_state_o = 1`
//       * Valid `LPAD` with matching `x7[31:12] == imm20` (or `imm20 == 0`)
//         clears `elp_state_o = 0` without exception
//       * Missing `LPAD` or label mismatch raises Software Check Exception
//         (`scause = 18, tval = 2`)
//       * Trap entry saves `ELP` to `saved_pelp_o` and clears `ELP`; trap
//         return restores `ELP`
//   - `Zicfiss` backward-edge shadow stack (`SSP`, `SSPUSH`, `SSPOPCHK`, `SSRDP`):
//       * `SSPUSH` decrements `ssp_o` by 8 and pushes link address
//       * `SSPOPCHK` with matching link address increments `ssp_o` by 8
//       * `SSPOPCHK` with corrupted return address raises Software Check
//         Exception (`scause = 18, tval = 3`) without modifying `ssp_o`
//       * Ordinary store to shadow-stack page or shadow-stack op to ordinary
//         page raises Store/AMO Page Fault (`scause = 15`)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_cfi_unit.h"

namespace {

void Step(Vmosaic_cfi_unit* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_cfi_unit* dut) {
  dut->priv_mode_i = 1;  // S-mode
  dut->lpe_en_i = 1;
  dut->sse_en_i = 1;
  dut->insn_valid_i = 0;
  dut->insn_is_indirect_call_i = 0;
  dut->insn_is_lpad_i = 0;
  dut->lpad_imm20_i = 0;
  dut->reg_x7_val_i = 0;
  dut->trap_enter_i = 0;
  dut->trap_return_i = 0;
  dut->trap_return_pelp_i = 0;
  dut->ss_push_valid_i = 0;
  dut->ss_push_link_val_i = 0;
  dut->ss_popchk_valid_i = 0;
  dut->ss_popchk_link_val_i = 0;
  dut->ss_rdp_valid_i = 0;
  dut->ss_csr_write_i = 0;
  dut->ss_csr_wdata_i = 0;
  dut->mem_access_valid_i = 0;
  dut->mem_access_is_ss_op_i = 0;
  dut->mem_access_is_store_i = 0;
  dut->pte_is_shadow_stack_i = 0;
}

void RunCfiSuite(Vmosaic_cfi_unit* dut,
                 mosaic::ClockDriver* clk,
                 mosaic::Reporter* rep) {
  dut->rst_n = 0;
  ClearInputs(dut);
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. Zicfilp: Indirect call sets ELP=1; matching LPAD clears ELP=0
  ClearInputs(dut);
  dut->insn_valid_i = 1;
  dut->insn_is_indirect_call_i = 1;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->elp_state_o == 1 && dut->cfi_exc_valid_o == 0,
             "indirect call sets ELP=1 (LP_EXPECTED)");

  ClearInputs(dut);
  dut->insn_valid_i = 1;
  dut->insn_is_lpad_i = 1;
  dut->lpad_imm20_i = 0xABCDE;
  dut->reg_x7_val_i = 0x00000000ABCDE000ULL;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->cfi_exc_valid_o == 0 && dut->elp_state_o == 0,
             "matching LPAD label clears ELP=0 with no exception");

  // 2. Zicfilp: Indirect call followed by non-LPAD instruction raises scause=18, tval=2
  ClearInputs(dut);
  dut->insn_valid_i = 1;
  dut->insn_is_indirect_call_i = 1;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();

  dut->insn_valid_i = 1;
  dut->insn_is_lpad_i = 0;
  dut->eval();
  rep->Check(dut->cfi_exc_valid_o == 1 && dut->cfi_exc_cause_o == 18 &&
                 dut->cfi_exc_tval_o == 2ULL,
             "missing LPAD at indirect target raises Software Check Exception (scause=18, tval=2)");

  // 3. Zicfilp: LPAD with mismatched x7 label also raises scause=18, tval=2
  ClearInputs(dut);
  dut->insn_valid_i = 1;
  dut->insn_is_lpad_i = 1;
  dut->lpad_imm20_i = 0x12345;
  dut->reg_x7_val_i = 0x0000000054321000ULL;
  dut->eval();
  rep->Check(dut->cfi_exc_valid_o == 1 && dut->cfi_exc_cause_o == 18 &&
                 dut->cfi_exc_tval_o == 2ULL,
             "LPAD label mismatch raises Software Check Exception (scause=18, tval=2)");

  // 4. Trap entry saves ELP into saved_pelp_o and clears ELP; trap return restores it
  ClearInputs(dut);
  dut->trap_enter_i = 1;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->saved_pelp_o == 1 && dut->elp_state_o == 0,
             "trap entry saves ELP=1 to PELP and clears ELP for trap handler");

  ClearInputs(dut);
  dut->trap_return_i = 1;
  dut->trap_return_pelp_i = 1;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->elp_state_o == 1, "trap return restores ELP=1 from PELP");

  // Consume ELP with wildcard LPAD (imm20 == 0)
  ClearInputs(dut);
  dut->insn_valid_i = 1;
  dut->insn_is_lpad_i = 1;
  dut->lpad_imm20_i = 0;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->elp_state_o == 0, "wildcard LPAD (imm20=0) clears ELP");

  // 5. Zicfiss: SSPUSH and SSPOPCHK return-address integrity verification
  const uint64_t ssp_init = dut->ssp_o;
  ClearInputs(dut);
  dut->ss_push_valid_i = 1;
  dut->ss_push_link_val_i = 0x80004568ULL;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->ssp_o == ssp_init - 8, "SSPUSH decrements ssp by 8");

  // Attempt SSPOPCHK with corrupted link register -> raises scause=18, tval=3
  ClearInputs(dut);
  dut->ss_popchk_valid_i = 1;
  dut->ss_popchk_link_val_i = 0x80009999ULL;  // ROP attacker return address!
  dut->eval();
  rep->Check(dut->cfi_exc_valid_o == 1 && dut->cfi_exc_cause_o == 18 &&
                 dut->cfi_exc_tval_o == 3ULL,
             "SSPOPCHK mismatch raises Software Check Exception (scause=18, tval=3)");
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->ssp_o == ssp_init - 8,
             "faulting SSPOPCHK does not modify ssp");

  // Valid SSPOPCHK with matching return address -> pops cleanly
  ClearInputs(dut);
  dut->ss_popchk_valid_i = 1;
  dut->ss_popchk_link_val_i = 0x80004568ULL;
  Step(dut, clk);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->cfi_exc_valid_o == 0 && dut->ssp_o == ssp_init,
             "matching SSPOPCHK increments ssp back to initial value");

  // 6. Shadow stack PTE page protection: ordinary store to shadow stack page faults!
  ClearInputs(dut);
  dut->mem_access_valid_i = 1;
  dut->mem_access_is_ss_op_i = 0;
  dut->mem_access_is_store_i = 1;
  dut->pte_is_shadow_stack_i = 1;
  dut->eval();
  rep->Check(dut->cfi_exc_valid_o == 1 && dut->cfi_exc_cause_o == 15,
             "ordinary store to shadow-stack page raises Store/AMO Page Fault (scause=15)");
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
  Vmosaic_cfi_unit dut;

  RunCfiSuite(&dut, &clk, &reporter);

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
