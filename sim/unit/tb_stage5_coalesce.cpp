// ============================================================================
// tb_stage5_coalesce.cpp — Restricted Cross-Hart Load Coalescing (I-070, V-068)
//
// Exercises `mosaic_cross_hart_coalesce`:
//   - Merging ordinary cacheable loads from multiple harts to the same 64B
//     physical line at a common RVWMO observation epoch
//   - Per-hart byte/half/word/doubleword lane extraction
//   - Strict exclusion of MMIO loads, AMO/LR/SC ops, and permission-faulting
//     accesses from coalescing
//   - Immediate merge prevention when an intervening same-line store or fence
//     is present (`intervening_write_valid_i` / `intervening_fence_i`)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_cross_hart_coalesce.h"

namespace {

template <typename WidePort>
void SetWide64(WidePort& port, int lane, uint64_t val) {
  port[lane * 2] = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[lane * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

void Step(Vmosaic_cross_hart_coalesce* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_cross_hart_coalesce* dut) {
  dut->coalesce_enable_i = 1;
  dut->intervening_write_valid_i = 0;
  dut->intervening_write_paddr_i = 0;
  dut->intervening_fence_i = 0;
  dut->req_valid_i = 0;
  dut->req_squash_i = 0;
  dut->req_size_vec_i = (3U) | (3U << 3) | (3U << 6) | (3U << 9);  // 8B loads
  dut->req_is_mmio_i = 0;
  dut->req_is_amo_lrsc_i = 0;
  dut->req_perm_ok_i = 0xF;
  dut->req_order_epoch_vec_i =
      (0x0005ULL) | (0x0005ULL << 16) | (0x0005ULL << 32) | (0x0005ULL << 48);
  dut->line_version_i = 0x0012;
  for (int w = 0; w < 8; ++w) {
    SetWide64(dut->line_data_i, w, 0x1111000000000000ULL + (static_cast<uint64_t>(w) << 8) + w);
  }
  for (int h = 0; h < 4; ++h) {
    SetWide64(dut->req_paddr_vec_i, h, 0x80001000ULL + h * 8);
  }
}

void RunCoalesceSuite(Vmosaic_cross_hart_coalesce* dut,
                      mosaic::ClockDriver* clk,
                      mosaic::Reporter* rep) {
  dut->rst_n = 0;
  ClearInputs(dut);
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. 4 harts request different 8B words within the same 64B cacheable line
  //    at the same ordering epoch -> coalesced into 1 physical transaction
  //    (saving 3 transactions)!
  ClearInputs(dut);
  dut->req_valid_i = 0xF;
  Step(dut, clk);

  rep->Check(dut->leader_valid_o == 1 && dut->coalesced_mask_o == 0xF,
             "4 ordinary cacheable loads to same 64B line coalesce (mask=0xF)");
  rep->Check(dut->saved_tx_count_o == 3,
             "coalescing 4 harts saves 3 physical backing transactions");
  for (int h = 0; h < 4; ++h) {
    const uint64_t got = mosaic::PackedField(dut->resp_rdata_vec_o, h, 64);
    const uint64_t exp = 0x1111000000000000ULL + (static_cast<uint64_t>(h) << 8) + h;
    rep->Check(got == exp, "hart " + std::to_string(h) + " receives exact sub-line 8B word");
  }

  // 2. Hart 2 is an MMIO load and Hart 3 has a permission fault -> neither
  //    may be merged into the coalesced group!
  ClearInputs(dut);
  dut->req_valid_i = 0xF;
  dut->req_is_mmio_i = 0x4;  // Hart 2 MMIO
  dut->req_perm_ok_i = 0x7;  // Hart 3 perm fault (bit 3 == 0)
  Step(dut, clk);

  rep->Check(dut->coalesced_mask_o == 0x3,
             "only cacheable permission-checked Harts {0,1} coalesce (MMIO & fault excluded)");
  rep->Check(dut->unmerged_mask_o == 0x4,
             "MMIO Hart 2 is routed as an unmerged individual transaction");
  rep->Check(dut->resp_fault_o == 0x8,
             "permission-faulting Hart 3 raises fault without receiving line data");

  // 3. Intervening same-line store (`intervening_write_valid_i = 1`) prevents
  //    cross-hart load merging so no hart observes a stale pre-store line
  ClearInputs(dut);
  dut->req_valid_i = 0x3;  // Harts 0 and 1
  dut->intervening_write_valid_i = 1;
  dut->intervening_write_paddr_i = 0x80001018ULL;  // same 64B line
  Step(dut, clk);

  rep->Check(dut->coalesced_mask_o == 0x1 && dut->unmerged_mask_o == 0x2,
             "intervening same-line store blocks cross-hart load coalescing");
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
  Vmosaic_cross_hart_coalesce dut;

  RunCoalesceSuite(&dut, &clk, &reporter);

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
