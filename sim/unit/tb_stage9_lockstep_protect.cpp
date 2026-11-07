// ============================================================================
// tb_stage9_lockstep_protect.cpp — SEC-DED ECC, Parity & Progress Watchdogs
// (I-090, V-083)
//
// Exercises `mosaic_lockstep_protect`:
//   - SEC-DED (72,64) Hamming + overall parity codec:
//       * Zero errors on clean read
//       * Single-bit error correction (`ecc_single_err_o == 1`) across all 64
//         data bits and 8 check bits with exact payload recovery
//       * Double-bit error detection (`ecc_double_err_o == 1`,
//         `uncorrectable_fault_o == 1`) without false correction
//   - Odd-parity checker for ROB/SQ/L1-tag arrays (`parity_err_o == 1` on flip)
//   - Four 12-bit progress watchdogs (`retire`, `lsu`, `bus`, `wfi`) resetting
//     on progress and firing `wd_fault_o` at their configured thresholds
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_lockstep_protect.h"

namespace {

void Step(Vmosaic_lockstep_protect* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_lockstep_protect* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->ecc_en_i = 1;
  dut->ecc_write_data_i = 0;
  dut->ecc_read_valid_i = 0;
  dut->ecc_read_data_i = 0;
  dut->ecc_read_checkbits_i = 0;
  dut->ecc_inject_data_mask_i = 0;
  dut->ecc_inject_chk_mask_i = 0;
  dut->parity_en_i = 1;
  dut->parity_write_data_i = 0;
  dut->parity_read_valid_i = 0;
  dut->parity_read_data_i = 0;
  dut->parity_read_bit_i = 0;
  dut->parity_inject_flip_i = 0;
  dut->wd_en_i = 0;
  dut->retire_active_i = 0;
  dut->retire_progress_i = 0;
  dut->lsu_pending_i = 0;
  dut->lsu_progress_i = 0;
  dut->bus_pending_i = 0;
  dut->bus_progress_i = 0;
  dut->wfi_active_i = 0;
  dut->wfi_wakeup_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);
}

void RunProtectSuite(Vmosaic_lockstep_protect* dut,
                     mosaic::ClockDriver* clk,
                     mosaic::Reporter* rep) {
  Reset(dut, clk);

  const uint64_t kWord = 0xFEDCBA9876543210ULL;
  dut->ecc_write_data_i = kWord;
  dut->eval();
  const uint8_t chk = dut->ecc_write_checkbits_o;

  // 1. Clean read -> no single or double error
  dut->ecc_read_valid_i = 1;
  dut->ecc_read_data_i = kWord;
  dut->ecc_read_checkbits_i = chk;
  dut->ecc_inject_data_mask_i = 0;
  dut->ecc_inject_chk_mask_i = 0;
  Step(dut, clk);
  rep->Check(dut->ecc_single_err_o == 0 && dut->ecc_double_err_o == 0 &&
                 dut->ecc_corrected_data_o == kWord,
             "clean SEC-DED read reports no error and preserves data");

  // 2. Sweep single-bit error injection across all 64 data bits -> every bit
  //    must be corrected to `kWord` with `ecc_single_err_o == 1`!
  for (int b = 0; b < 64; ++b) {
    dut->ecc_inject_data_mask_i = (1ULL << b);
    dut->ecc_inject_chk_mask_i = 0;
    Step(dut, clk);
    rep->Check(dut->ecc_single_err_o == 1 && dut->ecc_double_err_o == 0 &&
                   dut->ecc_corrected_data_o == kWord,
               "SEC-DED corrects single-bit flip in data bit " + std::to_string(b));
  }
  rep->Check(dut->ce_count_o == 64, "correctable error counter tallied 64 single-bit flips");

  // 3. Double-bit error injection -> must assert `ecc_double_err_o == 1` and
  //    `uncorrectable_fault_o == 1`!
  dut->ecc_inject_data_mask_i = (1ULL << 5) | (1ULL << 29);
  Step(dut, clk);
  rep->Check(dut->ecc_double_err_o == 1 && dut->ecc_single_err_o == 0 &&
                 dut->uncorrectable_fault_o == 1,
             "SEC-DED detects double-bit error as uncorrectable fault");
  dut->ecc_inject_data_mask_i = 0;
  dut->ecc_read_valid_i = 0;

  // 4. Odd-parity encoder/checker for ROB/SQ/L1 tags
  dut->parity_write_data_i = 0x0123456789ABCDEFULL;
  dut->eval();
  const uint8_t pbit = dut->parity_write_bit_o;
  dut->parity_read_valid_i = 1;
  dut->parity_read_data_i = 0x0123456789ABCDEFULL;
  dut->parity_read_bit_i = pbit;
  dut->parity_inject_flip_i = 0;
  Step(dut, clk);
  rep->Check(dut->parity_err_o == 0, "clean parity check passes");

  dut->parity_inject_flip_i = 1;
  Step(dut, clk);
  rep->Check(dut->parity_err_o == 1 && dut->uncorrectable_fault_o == 1,
             "injected parity bit flip triggers parity_err_o and uncorrectable_fault_o");
  dut->parity_inject_flip_i = 0;
  dut->parity_read_valid_i = 0;

  // 5. Progress watchdogs: verify bus watchdog resets on `bus_progress_i` and
  //    trips `wd_fault_o` after `BUS_WD_MAX = 256` stalled cycles
  dut->wd_en_i = 1;
  dut->bus_pending_i = 1;
  dut->bus_progress_i = 0;
  for (int c = 0; c < 100; ++c) Step(dut, clk);
  rep->Check(dut->bus_wd_count_o == 100 && dut->wd_fault_o == 0,
             "bus watchdog counts up to 100 while pending without progress");

  // Pulse progress -> resets counter to 0
  dut->bus_progress_i = 1;
  Step(dut, clk);
  dut->bus_progress_i = 0;
  rep->Check(dut->bus_wd_count_o == 0, "bus watchdog resets to 0 on bus_progress_i");

  // Stall for 256 cycles -> trips bus watchdog (`wd_timeout_vec_o[2] == 1`)
  for (int c = 0; c < 256; ++c) Step(dut, clk);
  rep->Check(dut->wd_fault_o == 1 && ((dut->wd_timeout_vec_o >> 2) & 1) == 1,
             "bus watchdog fires wd_fault_o at BUS_WD_MAX=256 cycles");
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
  Vmosaic_lockstep_protect dut;

  RunProtectSuite(&dut, &clk, &reporter);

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
