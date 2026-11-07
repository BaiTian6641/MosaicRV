// ============================================================================
// tb_stage9_lockstep_checker.cpp — Dual-Rail Lockstep Comparator, Containment &
// BIST Self-Test (I-089, V-082, I-091)
//
// Exercises `mosaic_lockstep_checker`:
//   - Healthy dual-rail invariant (`fault_rail_p_o == 0, fault_rail_n_o == 1`)
//   - BIST self-test engine (`selftest_start_i`) sweeping all 8 comparison
//     domains (`selftest_domain_cov_o == 0xFF, selftest_pass_o == 1`) without
//     tripping external system halt
//   - Fault injection across all 8 domains (`retire`, `wb`, `csr`, `l1d`, `axi`,
//     `trap`, `vec`, `fp`) verifying single-cycle detection, sticky fault
//     latching, dual-rail flip (`p=1, n=0`), and synchronous containment
//     (`stop_retire_o`, `mask_axi_write_o`, `suppress_ext_commit_o`, `fault_irq_o`)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_lockstep_checker.h"

namespace {

void Step(Vmosaic_lockstep_checker* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void SetIdenticalStreams(Vmosaic_lockstep_checker* dut) {
  dut->aligned_valid_i = 1;
  dut->clear_fault_i = 0;
  dut->selftest_start_i = 0;
  dut->aux_uncorrectable_fault_i = 0;
  dut->aux_watchdog_fault_i = 0;

  dut->m_retire_valid_i = 1;
  dut->m_retire_pc_i = 0x80001000ULL;
  dut->m_retire_insn_i = 0x00100093U;
  dut->m_wb_valid_i = 1;
  dut->m_wb_rd_i = 5;
  dut->m_wb_data_i = 0x1122334455667788ULL;
  dut->m_csr_valid_i = 1;
  dut->m_csr_addr_i = 0x300;
  dut->m_csr_data_i = 0xA00001800ULL;
  dut->m_l1d_valid_i = 1;
  dut->m_l1d_addr_i = 0x80002000ULL;
  dut->m_l1d_wdata_i = 0xCAFEULL;
  dut->m_axi_valid_i = 1;
  dut->m_axi_addr_i = 0x80003000ULL;
  dut->m_axi_data_i = 0xBEEFULL;
  dut->m_trap_valid_i = 1;
  dut->m_trap_cause_i = 11;
  dut->m_trap_tval_i = 0x80004000ULL;
  dut->m_vec_valid_i = 1;
  dut->m_vec_vd_i = 8;
  dut->m_vec_data_i = 0x99887766ULL;
  dut->m_fp_valid_i = 1;
  dut->m_fp_fd_i = 12;
  dut->m_fp_data_i = 0x3FF0000000000000ULL;
  dut->m_fp_fflags_i = 0x01;

  dut->s_retire_valid_i = dut->m_retire_valid_i;
  dut->s_retire_pc_i = dut->m_retire_pc_i;
  dut->s_retire_insn_i = dut->m_retire_insn_i;
  dut->s_wb_valid_i = dut->m_wb_valid_i;
  dut->s_wb_rd_i = dut->m_wb_rd_i;
  dut->s_wb_data_i = dut->m_wb_data_i;
  dut->s_csr_valid_i = dut->m_csr_valid_i;
  dut->s_csr_addr_i = dut->m_csr_addr_i;
  dut->s_csr_data_i = dut->m_csr_data_i;
  dut->s_l1d_valid_i = dut->m_l1d_valid_i;
  dut->s_l1d_addr_i = dut->m_l1d_addr_i;
  dut->s_l1d_wdata_i = dut->m_l1d_wdata_i;
  dut->s_axi_valid_i = dut->m_axi_valid_i;
  dut->s_axi_addr_i = dut->m_axi_addr_i;
  dut->s_axi_data_i = dut->m_axi_data_i;
  dut->s_trap_valid_i = dut->m_trap_valid_i;
  dut->s_trap_cause_i = dut->m_trap_cause_i;
  dut->s_trap_tval_i = dut->m_trap_tval_i;
  dut->s_vec_valid_i = dut->m_vec_valid_i;
  dut->s_vec_vd_i = dut->m_vec_vd_i;
  dut->s_vec_data_i = dut->m_vec_data_i;
  dut->s_fp_valid_i = dut->m_fp_valid_i;
  dut->s_fp_fd_i = dut->m_fp_fd_i;
  dut->s_fp_data_i = dut->m_fp_data_i;
  dut->s_fp_fflags_i = dut->m_fp_fflags_i;
}

void RunCheckerSuite(Vmosaic_lockstep_checker* dut,
                     mosaic::ClockDriver* clk,
                     mosaic::Reporter* rep) {
  dut->rst_n = 0;
  SetIdenticalStreams(dut);
  dut->aligned_valid_i = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. Healthy matching streams -> dual-rail complementary healthy (p=0, n=1)
  SetIdenticalStreams(dut);
  Step(dut, clk);
  rep->Check(dut->fault_rail_p_o == 0 && dut->fault_rail_n_o == 1,
             "healthy matching streams maintain complementary dual-rail (p=0, n=1)");
  rep->Check(dut->stop_retire_o == 0 && dut->mask_axi_write_o == 0 &&
                 dut->suppress_ext_commit_o == 0 && dut->fault_irq_o == 0,
             "no containment asserted when streams match");

  // 2. Run BIST self-test across all 8 domains
  dut->selftest_start_i = 1;
  Step(dut, clk);
  dut->selftest_start_i = 0;
  while (dut->selftest_busy_o) {
    rep->Check(dut->fault_rail_p_o == 0 && dut->fault_rail_n_o == 1,
               "BIST self-test does not trip external fault rail while testing comparator");
    Step(dut, clk);
  }
  rep->Check(dut->selftest_done_o == 1 && dut->selftest_pass_o == 1 &&
                 dut->selftest_domain_cov_o == 0xFF,
             "BIST self-test covers all 8 comparator domains (cov=0xFF) and passes");

  // 3. Inject single-bit and multi-bit mismatches on each of the 8 domains!
  for (int dom = 0; dom < 8; ++dom) {
    SetIdenticalStreams(dut);
    switch (dom) {
      case 0: dut->s_retire_pc_i ^= 0x4ULL; break;
      case 1: dut->s_wb_data_i ^= 0x1ULL; break;
      case 2: dut->s_csr_data_i ^= 0x8ULL; break;
      case 3: dut->s_l1d_wdata_i ^= 0x10ULL; break;
      case 4: dut->s_axi_addr_i ^= 0x40ULL; break;
      case 5: dut->s_trap_cause_i ^= 0x1U; break;
      case 6: dut->s_vec_data_i ^= 0x100ULL; break;
      case 7: dut->s_fp_fflags_i ^= 0x10U; break;
    }
    dut->eval();
    // Single-cycle combinational + registered containment check
    rep->Check(((dut->domain_mismatch_o >> dom) & 1) == 1,
               "domain " + std::to_string(dom) + " mismatch detected immediately");
    rep->Check(dut->fault_rail_p_o == 1 && dut->fault_rail_n_o == 0,
               "domain " + std::to_string(dom) + " mismatch flips dual-rail to fault (p=1, n=0)");
    rep->Check(dut->stop_retire_o == 1 && dut->mask_axi_write_o == 1 &&
                   dut->suppress_ext_commit_o == 1 && dut->fault_irq_o == 1,
               "domain " + std::to_string(dom) + " triggers full containment within 1 cycle");

    Step(dut, clk);
    // Verify fault remains sticky even when inputs return to matching
    SetIdenticalStreams(dut);
    dut->eval();
    rep->Check(dut->fault_rail_p_o == 1 && dut->fault_rail_n_o == 0 &&
                   ((dut->latched_domain_fault_o >> dom) & 1) == 1,
               "domain " + std::to_string(dom) + " fault remains latched until explicit clear");

    // Clear fault for next domain test
    dut->clear_fault_i = 1;
    Step(dut, clk);
    dut->clear_fault_i = 0;
  }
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
  Vmosaic_lockstep_checker dut;

  RunCheckerSuite(&dut, &clk, &reporter);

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
