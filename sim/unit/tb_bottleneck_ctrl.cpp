// ============================================================================
// tb_bottleneck_ctrl.cpp — Unit testbench for mosaic_bottleneck_ctrl (VX-04)
//
// Exercises:
//   - Trace-accounted PMU sampler: !l2_present_i masks L2 misses to 0;
//     incomplete pmu_wired_mask_i freezes conservative baseline
//   - 7-phase classification (THROUGHPUT, FRONTEND, BRANCH, DEPENDENCY,
//     MEMORY, COMPUTE, VECTOR) with enter/exit hysteresis & CONF_WIN
//   - Minimum dwell (MIN_DWELL), cooldown (COOLDOWN), and max switch cap
//   - Legal mode budget table invariants (demand_reserve_o >= MIN_DEMAND_RESERVE)
//   - Safe transition FSM: IDLE -> STOP_ADMIT -> DRAIN -> ACK -> PUBLISH -> COOLDOWN
//     requiring ALL 5 obligations (iq, fu, vrf, tok, shadow) before publish
//   - Clean abort on irq_abort_i and drain_timeout restoring previous mode & gen
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_bottleneck_ctrl.h"

namespace {

constexpr uint8_t kPhaseThroughput = 0;
constexpr uint8_t kPhaseFrontend   = 1;
constexpr uint8_t kPhaseBranch     = 2;
constexpr uint8_t kPhaseDependency = 3;
constexpr uint8_t kPhaseMemory     = 4;
constexpr uint8_t kPhaseCompute    = 5;
constexpr uint8_t kPhaseVector     = 6;

constexpr uint8_t kFsmIdle      = 0;
constexpr uint8_t kFsmStopAdmit = 1;
constexpr uint8_t kFsmDrain     = 2;
constexpr uint8_t kFsmAck       = 3;
constexpr uint8_t kFsmPublish   = 4;
constexpr uint8_t kFsmCooldown  = 5;

constexpr uint32_t kMinDemandReserve = 2;
constexpr uint32_t kTotalMshrBudget  = 8;
constexpr uint32_t kTotalLanes       = 8;

void ClearPmuEvents(Vmosaic_bottleneck_ctrl* dut) {
  dut->pmu_fe_stall_i     = 0;
  dut->pmu_br_recover_i   = 0;
  dut->pmu_dep_stall_i    = 0;
  dut->pmu_l1_miss_i      = 0;
  dut->pmu_l2_miss_i      = 0;
  dut->pmu_mshr_stall_i   = 0;
  dut->pmu_compute_busy_i = 0;
  dut->pmu_vec_active_i   = 0;
}

void CheckBudgetInvariants(Vmosaic_bottleneck_ctrl* dut, mosaic::Reporter* rep,
                           const char* where) {
  rep->Check(dut->demand_reserve_o >= kMinDemandReserve,
             std::string(where) + ": demand_reserve_o >= MIN_DEMAND_RESERVE");
  rep->Check(static_cast<uint32_t>(dut->mpp_budget_o) +
                     static_cast<uint32_t>(dut->demand_reserve_o) <=
                 kTotalMshrBudget,
             std::string(where) + ": mpp_budget + demand_reserve <= TOTAL_MSHR_BUDGET");
  rep->Check(dut->vec_lane_quota_o <= kTotalLanes && dut->shadow_lane_cap_o <= kTotalLanes,
             std::string(where) + ": lane quotas within TOTAL_LANES");
}

void Step(Vmosaic_bottleneck_ctrl* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
          const char* where = "step") {
  dut->clk_i = 0;
  dut->eval();
  if (!dut->rst_i) CheckBudgetInvariants(dut, rep, where);
  dut->clk_i = 1;
  dut->eval();
  if (!dut->rst_i) CheckBudgetInvariants(dut, rep, where);
  clk->Tick();
}

void Reset(Vmosaic_bottleneck_ctrl* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  dut->rst_i              = 1;
  dut->adaptive_en_i      = 0;
  dut->manual_en_i        = 0;
  dut->manual_mode_i      = 0;
  dut->switch_cap_reset_i = 0;
  dut->window_cycles_i    = 8;
  dut->enter_thresh_pct_i = 40;
  dut->exit_thresh_pct_i  = 20;
  dut->hyst_margin_pct_i  = 10;
  dut->pmu_wired_mask_i   = 0xFF;
  dut->l2_present_i       = 1;
  ClearPmuEvents(dut);
  dut->iq_drained_i     = 1;
  dut->fu_drained_i     = 1;
  dut->vrf_drained_i    = 1;
  dut->tok_drained_i    = 1;
  dut->shadow_drained_i = 1;
  dut->ack_valid_i      = 1;
  dut->irq_abort_i      = 0;
  for (int i = 0; i < 4; ++i) Step(dut, clk, rep, "reset");
  dut->rst_i = 0;
  dut->eval();
}

void WaitForIdle(Vmosaic_bottleneck_ctrl* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
                 int max_cyc = 40) {
  for (int i = 0; i < max_cyc; ++i) {
    if (dut->fsm_state_o == kFsmIdle) return;
    Step(dut, clk, rep, "wait_idle");
  }
}

void RunBottleneckSuite(Vmosaic_bottleneck_ctrl* dut, mosaic::ClockDriver* clk,
                        mosaic::Reporter* rep) {
  Reset(dut, clk, rep);

  rep->Check(dut->active_mode_o == kPhaseThroughput && dut->fsm_state_o == kFsmIdle,
             "reset starts in PHASE_THROUGHPUT / FSM_IDLE");
  rep->Check(dut->ctrl_gen_o == 1, "initial ctrl_gen_o is 1");

  // ------------------------------------------------------------------
  // 1. Absent L2 & unwired PMU guards (kills MOSAIC_BCTRL_MUTANT_UNWIRED_CTR)
  // ------------------------------------------------------------------
  dut->adaptive_en_i    = 1;
  dut->window_cycles_i  = 4;
  dut->l2_present_i     = 0;
  dut->pmu_wired_mask_i = 0xEF;  // all non-L2 counters wired, L2 absent
  ClearPmuEvents(dut);
  dut->pmu_l2_miss_i    = 10;    // floating/fake L2 miss signal when L2 is absent
  for (int i = 0; i < 28; ++i) {
    Step(dut, clk, rep, "absent_l2");
  }
  rep->Check(dut->l2_eff_used_o == 0, "l2_eff_used_o is 0 when !l2_present_i");
  rep->Check(dut->active_mode_o == kPhaseThroughput && dut->o_switch_ctr_o == 0,
             "absent L2 misses NEVER drive bottleneck switching");

  // Incomplete pmu_wired_mask_i freezes conservative baseline even with large stalls
  dut->l2_present_i     = 1;
  dut->pmu_wired_mask_i = 0x07;  // missing required counters
  ClearPmuEvents(dut);
  dut->pmu_fe_stall_i   = 12;
  dut->pmu_l1_miss_i    = 12;
  for (int i = 0; i < 28; ++i) {
    Step(dut, clk, rep, "unwired_pmu");
  }
  rep->Check(dut->pmu_valid_o == 0 && dut->baseline_frozen_o == 1,
             "unwired PMU signals assert baseline_frozen_o");
  rep->Check(dut->active_mode_o == kPhaseThroughput && dut->o_switch_ctr_o == 0,
             "unwired PMU freezes conservative THROUGHPUT baseline");

  // ------------------------------------------------------------------
  // 2. Safe transition FSM & all 5 drain obligations (kills EARLY_PUBLISH)
  // ------------------------------------------------------------------
  dut->adaptive_en_i    = 0;
  dut->manual_en_i      = 1;
  dut->manual_mode_i    = kPhaseMemory;
  dut->iq_drained_i     = 1;
  dut->fu_drained_i     = 1;
  dut->vrf_drained_i    = 1;
  dut->tok_drained_i    = 0;  // preview token still outstanding!
  dut->shadow_drained_i = 1;
  dut->ack_valid_i      = 1;

  Step(dut, clk, rep, "fsm_stop_admit");
  rep->Check(dut->fsm_state_o == kFsmStopAdmit && dut->stop_admit_o == 1,
             "FSM enters STOP_ADMIT with stop_admit_o=1");

  Step(dut, clk, rep, "fsm_drain_tok");
  rep->Check(dut->fsm_state_o == kFsmDrain, "FSM moves to DRAIN");

  const uint8_t gen_before = dut->ctrl_gen_o;
  for (int i = 0; i < 6; ++i) {
    Step(dut, clk, rep, "wait_tok_drain");
    rep->Check(dut->publish_o == 0 && dut->active_mode_o == kPhaseThroughput &&
                   dut->ctrl_gen_o == gen_before,
               "never publishes while tok_drained_i == 0");
  }

  // Settle tok_drained_i, hold shadow_drained_i == 0!
  dut->tok_drained_i    = 1;
  dut->shadow_drained_i = 0;
  for (int i = 0; i < 6; ++i) {
    Step(dut, clk, rep, "wait_shadow_drain");
    rep->Check(dut->publish_o == 0 && dut->active_mode_o == kPhaseThroughput &&
                   dut->ctrl_gen_o == gen_before,
               "never publishes while shadow_drained_i == 0");
  }

  // Release shadow_drained_i -> ACK -> late re-open test -> PUBLISH!
  dut->shadow_drained_i = 1;
  dut->ack_valid_i      = 0;
  Step(dut, clk, rep, "fsm_to_ack");
  rep->Check(dut->fsm_state_o == kFsmAck && dut->ack_req_o == 1,
             "FSM enters ACK once all 5 obligations drained");

  // Late obligation re-opens in ACK -> returns safely to DRAIN without publishing
  dut->tok_drained_i = 0;
  Step(dut, clk, rep, "ack_late_reopen");
  rep->Check(dut->fsm_state_o == kFsmDrain && dut->publish_o == 0,
             "late obligation in ACK returns cleanly to DRAIN");

  dut->tok_drained_i = 1;
  Step(dut, clk, rep, "ack_redrain");
  rep->Check(dut->fsm_state_o == kFsmAck, "FSM returns to ACK once drained again");
  dut->ack_valid_i = 1;
  Step(dut, clk, rep, "fsm_publish");
  rep->Check(dut->fsm_state_o == kFsmPublish && dut->publish_o == 1,
             "FSM enters PUBLISH for 1 cycle on ack_valid_i");
  rep->Check(dut->active_mode_o == kPhaseMemory && dut->ctrl_gen_o == gen_before + 1,
             "active_mode_o and ctrl_gen_o update atomically at PUBLISH");

  // ------------------------------------------------------------------
  // 3. Cooldown enforcement (kills MOSAIC_BCTRL_MUTANT_NO_COOLDOWN)
  // ------------------------------------------------------------------
  dut->manual_mode_i = kPhaseVector;  // immediate back-to-back request
  for (int i = 0; i < 8; ++i) {
    Step(dut, clk, rep, "cooldown_hold");
    rep->Check(dut->fsm_state_o == kFsmCooldown,
               "FSM stays in COOLDOWN for COOLDOWN=8 cycles");
    rep->Check(dut->active_mode_o == kPhaseMemory,
               "back-to-back switch blocked during COOLDOWN");
  }
  Step(dut, clk, rep, "cooldown_exit_start");
  rep->Check(dut->fsm_state_o == kFsmIdle || dut->fsm_state_o == kFsmStopAdmit,
             "after COOLDOWN expires, next transition may begin");

  // Let switch to VECTOR finish and test all 7 modes in legal budget table
  for (int cyc = 0; cyc < 20; ++cyc) {
    if (dut->active_mode_o == kPhaseVector && dut->fsm_state_o == kFsmIdle) break;
    Step(dut, clk, rep, "wait_vector_mode");
  }
  rep->Check(dut->active_mode_o == kPhaseVector, "manual switch to VECTOR completed");
  for (uint8_t m = 0; m <= 6; ++m) {
    dut->manual_mode_i = m;
    for (int cyc = 0; cyc < 20; ++cyc) {
      Step(dut, clk, rep, "manual_table");
      if (dut->active_mode_o == m && dut->fsm_state_o == kFsmIdle) break;
    }
    rep->Check(dut->active_mode_o == m, "manual mode switch succeeded for phase " + std::to_string(m));
  }
  dut->manual_mode_i = 7;  // illegal mode encoding
  dut->eval();
  rep->Check(dut->mode_illegal_o == 1, "illegal manual_mode_i=7 flagged");
  Step(dut, clk, rep, "illegal_manual");
  rep->Check(dut->active_mode_o == 6, "illegal manual mode does not switch");
  dut->manual_en_i = 0;

  // ------------------------------------------------------------------
  // 4. Clean Abort on irq_abort_i and drain_timeout (DRAIN_TIMEOUT=32)
  // ------------------------------------------------------------------
  dut->manual_en_i   = 1;
  dut->manual_mode_i = kPhaseFrontend;
  dut->iq_drained_i  = 0;  // stall drain
  const uint8_t prev_mode_1 = dut->active_mode_o;
  const uint8_t prev_gen_1  = dut->ctrl_gen_o;
  Step(dut, clk, rep, "abort_irq_start");  // STOP_ADMIT
  Step(dut, clk, rep, "abort_irq_drain");  // DRAIN
  dut->irq_abort_i = 1;
  Step(dut, clk, rep, "abort_irq_pulse");
  dut->irq_abort_i = 0;
  rep->Check(dut->abort_pulse_o == 1 && dut->last_aborted_o == 1,
             "irq_abort_i triggers clean abort");
  rep->Check(dut->active_mode_o == prev_mode_1 && dut->ctrl_gen_o == prev_gen_1,
             "irq_abort_i restores previous mode and preserves ctrl_gen_o");
  dut->manual_en_i  = 0;
  dut->iq_drained_i = 1;
  WaitForIdle(dut, clk, rep);

  // Drain timeout abort
  const uint32_t tout_before = dut->o_timeout_abort_ctr_o;
  dut->manual_en_i   = 1;
  dut->manual_mode_i = kPhaseBranch;
  dut->iq_drained_i  = 0;
  Step(dut, clk, rep, "tout_start");  // STOP_ADMIT
  for (int cyc = 0; cyc < 38; ++cyc) {
    Step(dut, clk, rep, "tout_wait");
    if (dut->abort_pulse_o) break;
  }
  rep->Check(dut->o_timeout_abort_ctr_o == tout_before + 1 && dut->last_aborted_o == 1,
             "drain_timeout aborts cleanly and increments timeout counter");
  rep->Check(dut->active_mode_o == prev_mode_1 && dut->ctrl_gen_o == prev_gen_1,
             "drain_timeout restores previous mode and preserves ctrl_gen_o");
  dut->manual_en_i  = 0;
  dut->iq_drained_i = 1;
  WaitForIdle(dut, clk, rep);

  // Return cleanly to THROUGHPUT for adaptive tests
  dut->manual_en_i   = 1;
  dut->manual_mode_i = kPhaseThroughput;
  for (int cyc = 0; cyc < 20; ++cyc) {
    Step(dut, clk, rep, "return_throughput");
    if (dut->active_mode_o == kPhaseThroughput && dut->fsm_state_o == kFsmIdle) break;
  }
  dut->manual_en_i = 0;

  // ------------------------------------------------------------------
  // 5. Adaptive classification, hysteresis, MIN_DWELL, CONF_WIN, max switch cap
  // ------------------------------------------------------------------
  dut->adaptive_en_i      = 1;
  dut->pmu_wired_mask_i   = 0xFF;
  dut->l2_present_i       = 1;
  dut->window_cycles_i    = 4;
  dut->enter_thresh_pct_i = 40;
  dut->exit_thresh_pct_i  = 20;
  dut->hyst_margin_pct_i  = 10;
  dut->switch_cap_reset_i = 1;
  Step(dut, clk, rep, "reset_epoch");
  dut->switch_cap_reset_i = 0;

  // Transient single-window spike -> must NOT switch (CONF_WIN=2)
  ClearPmuEvents(dut);
  dut->pmu_br_recover_i = 1;
  for (int i = 0; i < 4; ++i) Step(dut, clk, rep, "spike_win1");
  ClearPmuEvents(dut);
  for (int i = 0; i < 16; ++i) Step(dut, clk, rep, "spike_calm");
  rep->Check(dut->active_mode_o == kPhaseThroughput,
             "single-window transient spike suppressed by CONF_WIN=2");

  // Sustained VECTOR phase -> satisfies CONF_WIN=2 & MIN_DWELL=16 -> switches to VECTOR
  dut->pmu_vec_active_i = 1;  // 100% vector active
  for (int i = 0; i < 30; ++i) {
    Step(dut, clk, rep, "adapt_vector");
    if (dut->active_mode_o == kPhaseVector && dut->fsm_state_o == kFsmIdle) break;
  }
  rep->Check(dut->active_mode_o == kPhaseVector, "adaptive switched to PHASE_VECTOR");

  // Hysteresis band: 1 event out of 4 cycles = 25% (between exit=20% and enter=40%)
  // -> MUST stay in PHASE_VECTOR without oscillating back to THROUGHPUT!
  ClearPmuEvents(dut);
  for (int w = 0; w < 6; ++w) {
    dut->pmu_vec_active_i = 1;
    Step(dut, clk, rep, "hyst_band_1");
    dut->pmu_vec_active_i = 0;
    for (int k = 0; k < 3; ++k) Step(dut, clk, rep, "hyst_band_0");
  }
  rep->Check(dut->active_mode_o == kPhaseVector,
             "exit hysteresis holds PHASE_VECTOR at 25% (>20% exit, <40% enter)");

  // Adaptive classification coverage for DEPENDENCY, COMPUTE, FRONTEND, BRANCH, MEMORY, THROUGHPUT
  const struct {
    uint8_t expected;
    const char* name;
  } adapt_seq[] = {
      {kPhaseDependency, "adapt_dependency"},
      {kPhaseCompute,    "adapt_compute"},
      {kPhaseFrontend,   "adapt_frontend"},
      {kPhaseBranch,     "adapt_branch"},
      {kPhaseMemory,     "adapt_memory"},
      {kPhaseThroughput, "adapt_throughput"},
  };
  for (const auto& item : adapt_seq) {
    dut->switch_cap_reset_i = 1;
    Step(dut, clk, rep, "adapt_seq_epoch");
    dut->switch_cap_reset_i = 0;
    ClearPmuEvents(dut);
    if (item.expected == kPhaseDependency) dut->pmu_dep_stall_i    = 2;
    if (item.expected == kPhaseCompute)    dut->pmu_compute_busy_i = 2;
    if (item.expected == kPhaseFrontend)   dut->pmu_fe_stall_i     = 2;
    if (item.expected == kPhaseBranch)     dut->pmu_br_recover_i   = 2;
    if (item.expected == kPhaseMemory)     dut->pmu_l2_miss_i      = 2;
    for (int i = 0; i < 40; ++i) {
      Step(dut, clk, rep, item.name);
      if (dut->active_mode_o == item.expected && dut->fsm_state_o == kFsmIdle) break;
    }
    rep->Check(dut->active_mode_o == item.expected,
               std::string("adaptive classified ") + item.name);
  }

  // Test MAX_SWITCH_CAP=8 within SWITCH_EPOCH_CYC=256 using window_cycles_i=1
  dut->window_cycles_i    = 1;
  dut->switch_cap_reset_i = 1;
  Step(dut, clk, rep, "cap_epoch_reset");
  dut->switch_cap_reset_i = 0;

  const uint32_t sw_start = dut->o_switch_ctr_o;
  for (int round = 0; round < 10; ++round) {
    ClearPmuEvents(dut);
    if ((round % 2) == 0) dut->pmu_fe_stall_i = 1;
    else                  dut->pmu_dep_stall_i = 1;
    for (int cyc = 0; cyc < 31; ++cyc) {
      Step(dut, clk, rep, "rapid_switch");
    }
    if (dut->switch_capped_o) break;
  }
  rep->Check(dut->o_switch_ctr_o == sw_start + 8 && dut->switch_capped_o == 1,
             "MAX_SWITCH_CAP=8 caps adaptive thrashing inside epoch");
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
  Vmosaic_bottleneck_ctrl dut;

  RunBottleneckSuite(&dut, &clk, &reporter);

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
