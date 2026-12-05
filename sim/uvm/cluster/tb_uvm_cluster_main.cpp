// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/cluster/tb_uvm_cluster_main.cpp
//
// Verilator 5.052 C++ Driver for MosaicRV Wave 23 Track 23-B Cluster/Bus/RAS
// IEEE 1800.2-Aligned SystemVerilog UVM Verification Suite.
//
// CLI Options:
//   --seed <N>          Base random seed (default: 1)
//   --seeds <K>         Number of seeds to execute (default: 108)
//   --suite <name>      all | coh | bus | dcls (default: all)
//   --negative-control  Run 6-probe non-vacuous SVA/scoreboard self-test
//   --cov-out <path>    Coverage JSON output path (default: cluster_uvm_coverage.json)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "Vtb_uvm_cluster_top.h"

namespace {

void PrintUsage(const char* prog) {
  std::fprintf(
      stderr,
      "Usage: %s [--seed N] [--seeds K] [--suite all|coh|bus|dcls] "
      "[--negative-control] [--cov-out path]\n",
      prog);
}

}  // namespace

int main(int argc, char** argv) {
  int base_seed = 1;
  int num_seeds = 108;
  int suite_sel = 0;  // 0=all, 1=coh, 2=bus, 3=dcls
  bool neg_ctrl = false;
  std::string cov_out = "cluster_uvm_coverage.json";

  std::vector<std::string> pass_args;
  pass_args.emplace_back(argv[0]);

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--seed") == 0 && (i + 1) < argc) {
      base_seed = std::atoi(argv[++i]);
    } else if (std::strcmp(argv[i], "--seeds") == 0 && (i + 1) < argc) {
      num_seeds = std::atoi(argv[++i]);
    } else if (std::strcmp(argv[i], "--suite") == 0 && (i + 1) < argc) {
      const char* s = argv[++i];
      if (std::strcmp(s, "all") == 0) {
        suite_sel = 0;
      } else if (std::strcmp(s, "coh") == 0) {
        suite_sel = 1;
      } else if (std::strcmp(s, "bus") == 0) {
        suite_sel = 2;
      } else if (std::strcmp(s, "dcls") == 0) {
        suite_sel = 3;
      } else {
        PrintUsage(argv[0]);
        return 2;
      }
    } else if (std::strcmp(argv[i], "--negative-control") == 0) {
      neg_ctrl = true;
    } else if (std::strcmp(argv[i], "--cov-out") == 0 && (i + 1) < argc) {
      cov_out = argv[++i];
    } else if (std::strcmp(argv[i], "--help") == 0 || std::strcmp(argv[i], "-h") == 0) {
      PrintUsage(argv[0]);
      return 0;
    } else if (argv[i][0] == '+') {
      pass_args.emplace_back(argv[i]);
    } else {
      std::fprintf(stderr, "Unknown argument: %s\n", argv[i]);
      PrintUsage(argv[0]);
      return 2;
    }
  }

  pass_args.emplace_back("+BASE_SEED=" + std::to_string(base_seed));
  pass_args.emplace_back("+NUM_SEEDS=" + std::to_string(num_seeds));
  pass_args.emplace_back("+SUITE=" + std::to_string(suite_sel));
  pass_args.emplace_back(std::string("+NEG_CTRL=") + (neg_ctrl ? "1" : "0"));
  pass_args.emplace_back("+COV_OUT=" + cov_out);

  std::vector<char*> v_argv;
  v_argv.reserve(pass_args.size());
  for (std::string& s : pass_args) {
    v_argv.push_back(s.data());
  }

  auto ctx = std::make_unique<VerilatedContext>();
  ctx->commandArgs(static_cast<int>(v_argv.size()), v_argv.data());
  auto top = std::make_unique<Vtb_uvm_cluster_top>(ctx.get(), "tb_uvm_cluster_top");

  top->clk_i = 0;
  top->eval();

  constexpr uint64_t kHalfPeriod = 5ULL;
  constexpr uint64_t kMaxSimTime = 500000000ULL;
  uint64_t next_clk_time = kHalfPeriod;
  while (!ctx->gotFinish() && ctx->time() < kMaxSimTime) {
    uint64_t next_t = next_clk_time;
    if (top->eventsPending()) {
      const uint64_t ev_t = top->nextTimeSlot();
      if (ev_t < next_t) {
        next_t = ev_t;
      }
    }
    ctx->time(next_t);
    if (next_t == next_clk_time) {
      top->clk_i = !top->clk_i;
      next_clk_time += kHalfPeriod;
    }
    top->eval();
  }

  const bool done = (top->sim_done_o != 0);
  const bool pass = (top->sim_pass_o != 0);
  top->final();

  if (!done) {
    std::fprintf(stderr, "[FATAL] Cluster UVM simulation hit watchdog timeout!\n");
    return 1;
  }
  return pass ? 0 : 1;
}
