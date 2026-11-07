// ============================================================================
// tb_stage5_cohort_fsm.cpp — Cohort Divergence, Trap & Rejoin FSM (I-069, V-067)
//
// Exercises `mosaic_cohort_fsm`:
//   - Cohort formation across aligned harts
//   - Branch divergence splitting only the diverging member(s)
//   - Single-hart synchronous fault or interrupt splits the faulting hart to
//     its trap vector (`tvec`) without holding or trapping peer members
//   - Opportunistic barrier-free reconvergence when PC, instruction, privilege,
//     ASID, and `frm` match again
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_cohort_fsm.h"

namespace {

template <typename WidePort>
void SetWide64(WidePort& port, int lane, uint64_t val) {
  port[lane * 2] = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[lane * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

template <typename WidePort>
void SetWide32(WidePort& port, int lane, uint32_t val) {
  port[lane] = val;
}

void Step(Vmosaic_cohort_fsm* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void InitInputs(Vmosaic_cohort_fsm* dut) {
  dut->cohort_enable_i = 1;
  dut->hart_ready_i = 0xF;
  dut->hart_priv_vec_i = (1U) | (1U << 2) | (1U << 4) | (1U << 6);
  dut->hart_asid_vec_i = (0x10ULL) | (0x10ULL << 16) | (0x10ULL << 32) | (0x10ULL << 48);
  dut->hart_frm_vec_i = 0;
  dut->hart_branch_taken_i = 0;
  dut->hart_trap_i = 0;
  dut->hart_irq_i = 0;
  dut->hart_wfi_i = 0;
  dut->hart_mem_stall_i = 0;
  for (int h = 0; h < 4; ++h) {
    SetWide64(dut->hart_pc_vec_i, h, 0x80002000ULL);
    SetWide32(dut->hart_insn_vec_i, h, 0x00100093U);
    SetWide64(dut->hart_branch_target_vec_i, h, 0x80003000ULL);
    SetWide64(dut->hart_tvec_vec_i, h, 0x80009000ULL);
  }
}

void RunCohortFsmSuite(Vmosaic_cohort_fsm* dut,
                       mosaic::ClockDriver* clk,
                       mosaic::Reporter* rep) {
  dut->rst_n = 0;
  InitInputs(dut);
  dut->hart_ready_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. All 4 harts ready at same PC/insn/priv/ASID -> forms 4-member cohort
  InitInputs(dut);
  Step(dut, clk);
  rep->Check(dut->cohort_active_o == 1 && dut->cohort_mask_o == 0xF,
             "4 aligned harts form a 4-hart cohort (mask=0xF)");

  // 2. Hart 2 takes a divergent branch -> splits Hart 2 from cohort while
  //    Harts 0, 1, 3 continue in cohort (mask=0xB)
  dut->hart_branch_taken_i = 0x4;  // Hart 2 branches
  SetWide64(dut->hart_branch_target_vec_i, 2, 0x80004000ULL);
  Step(dut, clk);
  dut->hart_branch_taken_i = 0;
  rep->Check(dut->cohort_mask_o == 0xB,
             "divergent branch splits only Hart 2, leaving Harts {0,1,3} in cohort (0xB)");
  rep->Check(mosaic::PackedField(dut->next_pc_vec_o, 2, 64) == 0x80004000ULL,
             "Hart 2 redirects to branch target 0x80004000");
  rep->Check(mosaic::PackedField(dut->next_pc_vec_o, 0, 64) == 0x80002004ULL,
             "cohort leader Hart 0 advances sequentially to 0x80002004");

  // 3. Hart 1 takes a synchronous trap -> splits Hart 1 immediately to trap
  //    vector without trapping Harts 0 or 3!
  for (int h = 0; h < 4; ++h) {
    SetWide64(dut->hart_pc_vec_i, h, 0x80002004ULL);
  }
  SetWide64(dut->hart_pc_vec_i, 2, 0x80004000ULL);
  dut->hart_trap_i = 0x2;  // Hart 1 traps
  Step(dut, clk);
  dut->hart_trap_i = 0;

  rep->Check(dut->trap_taken_mask_o == 0x2,
             "only faulting Hart 1 takes trap (no duplicate trap on peers)");
  rep->Check(dut->cohort_mask_o == 0x9,
             "Harts {0,3} remain in cohort (0x9) after Hart 1 traps");
  rep->Check(mosaic::PackedField(dut->next_pc_vec_o, 1, 64) == 0x80009000ULL,
             "Hart 1 redirects to its stvec/mtvec 0x80009000");

  // 4. Opportunistic reconvergence: all 4 harts reach 0x80005000 with matching
  //    ASID -> rejoin! First test that mismatched ASID prevents false rejoin.
  for (int h = 0; h < 4; ++h) {
    SetWide64(dut->hart_pc_vec_i, h, 0x80005000ULL);
  }
  // Set Hart 2 ASID different (0x99 vs 0x10)
  dut->hart_asid_vec_i = (0x10ULL) | (0x10ULL << 16) | (0x99ULL << 32) | (0x10ULL << 48);
  Step(dut, clk);
  rep->Check((dut->cohort_mask_o & 0x4) == 0,
             "Hart 2 with mismatched ASID is not falsely rejoined at same PC");

  // Restore matching ASID on all 4 harts -> full 4-hart reconvergence
  dut->hart_asid_vec_i = (0x10ULL) | (0x10ULL << 16) | (0x10ULL << 32) | (0x10ULL << 48);
  Step(dut, clk);
  rep->Check(dut->cohort_mask_o == 0xF && dut->rejoin_count_o >= 1,
             "all 4 harts opportunistically reconverge without software barrier");
  rep->Check(dut->credits_o == 8, "cohort credit pool conserved across split/rejoin");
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
  Vmosaic_cohort_fsm dut;

  RunCohortFsmSuite(&dut, &clk, &reporter);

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
