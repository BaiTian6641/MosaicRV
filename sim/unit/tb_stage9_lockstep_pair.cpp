// ============================================================================
// tb_stage9_lockstep_pair.cpp — DCLS Master/Shadow Wrapper & Time-Diversity
// Delay Verification (I-088, V-081, V-084)
//
// Exercises `mosaic_lockstep_pair`:
//   - 2-cycle shadow input delay (`SHADOW_DELAY_CYCLES = 2`) with inverted
//     polarity control signals (`shadow_halt_n_o`, `shadow_ext_irq_n_o`,
//     `shadow_bus_resp_data_inv_o`)
//   - 2-cycle master output delay pipe aligning master retire/WB/AXI streams
//     with the delayed shadow core streams
//   - Strict master-only external forwarding (`ext_commit_valid_o`,
//     `ext_axi_awvalid_o`) and immediate containment gating on `fault_halt_i`,
//     `suppress_ext_commit_i`, and `mask_axi_write_i`
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_lockstep_pair.h"

namespace {

void Step(Vmosaic_lockstep_pair* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_lockstep_pair* dut) {
  dut->lockstep_en_i = 1;
  dut->fault_halt_i = 0;
  dut->suppress_ext_commit_i = 0;
  dut->mask_axi_write_i = 0;
  dut->ext_irq_i = 0;
  dut->timer_irq_i = 0;
  dut->soft_irq_i = 0;
  dut->bus_resp_valid_i = 0;
  dut->bus_resp_data_i = 0;
  dut->bus_resp_err_i = 0;

  dut->master_retire_valid_i = 0;
  dut->master_retire_pc_i = 0;
  dut->master_retire_insn_i = 0;
  dut->master_wb_rd_i = 0;
  dut->master_wb_data_i = 0;
  dut->master_axi_awvalid_i = 0;
  dut->master_axi_awaddr_i = 0;
  dut->master_axi_wvalid_i = 0;
  dut->master_axi_wdata_i = 0;
  dut->master_axi_arvalid_i = 0;
  dut->master_axi_araddr_i = 0;

  dut->shadow_retire_valid_i = 0;
  dut->shadow_retire_pc_i = 0;
  dut->shadow_retire_insn_i = 0;
  dut->shadow_wb_rd_i = 0;
  dut->shadow_wb_data_i = 0;
  dut->shadow_axi_awvalid_i = 0;
  dut->shadow_axi_awaddr_i = 0;
  dut->shadow_axi_wvalid_i = 0;
  dut->shadow_axi_wdata_i = 0;
  dut->shadow_axi_arvalid_i = 0;
  dut->shadow_axi_araddr_i = 0;
}

void RunLockstepPairSuite(Vmosaic_lockstep_pair* dut,
                          mosaic::ClockDriver* clk,
                          mosaic::Reporter* rep) {
  dut->rst_n = 0;
  ClearInputs(dut);
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);
  Step(dut, clk);

  // 1. Verify 2-cycle time-diversity delay and inverted polarity on shadow inputs
  dut->ext_irq_i = 1;
  dut->bus_resp_valid_i = 1;
  dut->bus_resp_data_i = 0x123456789ABCDEF0ULL;
  dut->eval();
  rep->Check(dut->master_ext_irq_o == 1 && dut->master_bus_resp_valid_o == 1,
             "master receives external interrupt and bus response immediately");
  rep->Check(dut->shadow_ext_irq_n_o == 1,
             "shadow does NOT see external interrupt on cycle 0 (active-low n=1)");

  Step(dut, clk);
  dut->ext_irq_i = 0;
  dut->bus_resp_valid_i = 0;
  rep->Check(dut->shadow_ext_irq_n_o == 1,
             "shadow does NOT see external interrupt after 1 cycle (2-cycle delay)");

  Step(dut, clk);
  rep->Check(dut->shadow_ext_irq_n_o == 0 && dut->shadow_bus_resp_valid_n_o == 0,
             "shadow receives active-low interrupt & bus response after 2 cycles");
  rep->Check(dut->shadow_bus_resp_data_inv_o == ~0x123456789ABCDEF0ULL,
             "shadow receives bitwise-inverted bus response payload");

  // 2. Verify master output delay pipe aligns with 2-cycle delayed shadow core
  dut->master_retire_valid_i = 1;
  dut->master_retire_pc_i = 0x80004000ULL;
  dut->master_retire_insn_i = 0x00500113U;
  dut->master_wb_rd_i = 2;
  dut->master_wb_data_i = 0x55AAULL;
  dut->eval();
  rep->Check(dut->ext_commit_valid_o == 1 && dut->ext_commit_pc_o == 0x80004000ULL,
             "external commit forwards master retirement immediately when healthy");

  Step(dut, clk);
  ClearInputs(dut);
  rep->Check(dut->aligned_master_retire_valid_o == 0,
             "aligned master stream waits in 2-stage pipe (stage 1)");

  // On cycle 2, shadow retires the same instruction
  dut->shadow_retire_valid_i = 1;
  dut->shadow_retire_pc_i = 0x80004000ULL;
  dut->shadow_retire_insn_i = 0x00500113U;
  dut->shadow_wb_rd_i = 2;
  dut->shadow_wb_data_i = 0x55AAULL;
  Step(dut, clk);

  rep->Check(dut->aligned_valid_o == 1 &&
                 dut->aligned_master_retire_valid_o == 1 &&
                 dut->aligned_shadow_retire_valid_o == 1,
             "master and shadow retirements align at comparator input on cycle 2");
  rep->Check(dut->aligned_master_retire_pc_o == dut->aligned_shadow_retire_pc_o &&
                 dut->aligned_master_wb_data_o == dut->aligned_shadow_wb_data_o,
             "aligned master and shadow PC and WB data match identically");

  // 3. Verify shadow never leaks onto external bus, and containment immediately
  //    blocks external commit and AXI writes
  ClearInputs(dut);
  dut->shadow_retire_valid_i = 1;
  dut->shadow_axi_awvalid_i = 1;
  dut->shadow_axi_wvalid_i = 1;
  dut->eval();
  rep->Check(dut->ext_commit_valid_o == 0 && dut->ext_axi_awvalid_o == 0 &&
                 dut->ext_axi_wvalid_o == 0,
             "shadow core never drives external commit or AXI write channels");

  ClearInputs(dut);
  dut->master_retire_valid_i = 1;
  dut->master_axi_awvalid_i = 1;
  dut->master_axi_wvalid_i = 1;
  dut->suppress_ext_commit_i = 1;
  dut->mask_axi_write_i = 1;
  dut->eval();
  rep->Check(dut->ext_commit_valid_o == 0 && dut->ext_axi_awvalid_o == 0 &&
                 dut->ext_axi_wvalid_o == 0,
             "containment immediately masks external commit and AXI writes");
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
  Vmosaic_lockstep_pair dut;

  RunLockstepPairSuite(&dut, &clk, &reporter);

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
