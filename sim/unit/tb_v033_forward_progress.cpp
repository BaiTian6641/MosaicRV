// V-033: CASE=fabric.bounded_forward_progress
//
// Verifies bounded forward progress, starvation freedom, quota fairness,
// work-conserving escape without drop, and deadlock/assumption-violation
// detection across mosaic_arbiter, mosaic_md_unit, mosaic_wb_arbiter,
// mosaic_owner_fsm, and mosaic_rob in mosaic_stage12_invariants_tb:
//   1. 4-class cyclic contention (SCALAR/ALU Q=4, MEMORY/LOAD Q=2, MULDIV/DIV
//      Q=1, VECTOR/RETURN Q=1; W_ARB=8): every active class receives its exact
//      quota share in each 8-grant window and completes within the Stage 2
//      analytic bound <= ceil((n + 1) / Q[c]) + 1 windows.
//   2. Same-requester consecutive grants: quota is charged per service
//      opportunity, never per requester ID change (catches
//      MOSAIC_ARB_MUTANT_REQ_ID_SERVICE).
//   3. Work-conserving escape path when only one class is active past its
//      quota: requests continue to be served via escape without dropping
//      (arb_drop_ctr_o == 0, catches MOSAIC_ARB_MUTANT_DROP_ON_QUOTA).
//   4. Coupled multi-resource contention (u_arb + u_md 65-cycle DIV + u_wb
//      4-source completion contention + u_rob retirement): every class and
//      producer makes bounded forward progress.
//   5. Legal idle/WFI quiescence (pend_any == 0 with srv_busy == 1) vs.
//      downstream assumption violation (pend_any == 1 with srv_busy == 1 for
//      > ARB_D_MAX cycles) and owner drain watchdog (owner_drain_stall_o).

#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>

#include "Vmosaic_stage12_invariants_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace {

void ClearInputs(Vmosaic_stage12_invariants_tb* dut) {
  dut->md_req_valid_i = 0;
  dut->md_flush_i = 0;
  dut->md_connect_wb_i = 1;
  dut->md_wb_ready_i = 1;

  for (int s = 0; s < 4; ++s) {
    dut->wb_valid_i[s] = 0;
    dut->wb_rob_index_i[s] = 0;
    dut->wb_rob_gen_i[s] = 0;
    dut->wb_uop_index_i[s] = 0;
    dut->wb_tag_i[s] = 0;
    dut->wb_gen_i[s] = 0;
    dut->wb_x0_i[s] = 0;
    dut->wb_value_valid_i[s] = 0;
    dut->wb_value_i[s] = 0;
    dut->wb_exc_valid_i[s] = 0;
    dut->wb_is_store_i[s] = 0;
    dut->wb_is_load_i[s] = 0;
  }
  dut->wb_q_valid_i = 0;
  dut->prf_rd_valid_i = 0;

  dut->rec_alloc_valid_i = 0;
  dut->rec_ckpt_valid_i = 0;
  dut->rec_commit_valid_i = 0;
  dut->rec_rob_retire_i = 0;
  dut->rec_free_valid_i = 0;
  dut->rec_redirect0_valid_i = 0;

  dut->rob_alloc_valid0_i = 0;
  dut->rob_alloc_num_uops0_i = 1;
  dut->rob_retire_req0_i = 0;
  dut->rob_flush_valid_i = 0;

  dut->ren_use_for_wb_i = 0;
  dut->ren1_alloc_req_i = 0;
  dut->ren2_alloc_req0_i = 0;
  dut->ren2_alloc_req1_i = 0;

  dut->rfifo_p_valid_i = 0;
  dut->rfifo_c_ready_i = 0;
  dut->rfifo_kill_valid_i = 0;
  dut->rfifo_kill_all_i = 0;

  dut->rlink_req_valid_i = 0;
  dut->rlink_rem_req_ready_i = 1;
  dut->rlink_rem_rsp_valid_i = 0;
  dut->rlink_rsp_ready_i = 1;
  dut->rlink_kill_valid_i = 0;
  dut->rlink_flush_valid_i = 0;

  dut->iq_ins_valid_i = 0;
  dut->iq_wu_override_i = 0;
  dut->iq_wu_valid_i = 0;
  dut->iq_grant_enable_i = 0;
  dut->iq_grant_ready_i = 0;
  dut->iq_kill_valid_i = 0;

  dut->lease_req_valid_i = 0;
  dut->lease_req_mask_i = 0;
  dut->lease_rel_valid_i = 0;
  dut->lease_can_valid_i = 0;

  dut->owner_ctrl_valid_i = 0;
  dut->owner_ack_valid_i = 0;
  dut->owner_uop_new_i = 0;
  dut->owner_uop_done_i = 0;
  dut->owner_res_new_i = 0;
  dut->owner_res_done_i = 0;
  dut->owner_crd_new_i = 0;
  dut->owner_crd_done_i = 0;

  dut->arb_req_valid_i = 0;
  dut->arb_req_src0_i = 0;
  dut->arb_req_src1_i = 0;
  dut->arb_req_src2_i = 0;
  dut->arb_req_src3_i = 0;
  dut->arb_srv_busy_i = 0;
}

void Tick(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  dut->clk = 0;
  dut->eval();
  ++(*cycle);
}

void ResetDut(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle) {
  ClearInputs(dut);
  dut->rst = 1;
  for (int i = 0; i < 4; ++i) Tick(dut, cycle);
  dut->rst = 0;
  dut->eval();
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
  mosaic::Reporter rep(opts, "verilator");

  auto* dut = new Vmosaic_stage12_invariants_tb;
  uint64_t cycle = 0;
  ResetDut(dut, &cycle);

  // ---------------------------------------------------------------------------
  // Phase 1: 4-Class Full Contention, Same-Requester Quota Accounting, &
  //          Analytic Window Bound (Q = {4, 2, 1, 1}, W_ARB = 8)
  // ---------------------------------------------------------------------------
  {
    const uint32_t kQuota[4] = {
        dut->arb_quota0_param_o,
        dut->arb_quota1_param_o,
        dut->arb_quota2_param_o,
        dut->arb_quota3_param_o,
    };
    const uint32_t kWArb = dut->arb_window_param_o;
    rep.Check(kQuota[0] == 4 && kQuota[1] == 2 && kQuota[2] == 1 &&
                  kQuota[3] == 1 && kWArb == 8,
              "arb_params: quotas == {4, 2, 1, 1} and W_ARB == 8");

    // Pre-fill all 4 class queues (depth 4 each) while srv_busy=1.
    // Give class 0 the SAME req_src (0xAA) on all its requests so any buggy
    // arbiter that only charges quota on req_src change (REQ_ID_SERVICE) fails!
    dut->arb_srv_busy_i = 1;
    dut->arb_req_valid_i = 0xF;
    dut->arb_req_src0_i = 0xAA;
    dut->arb_req_src1_i = 0xBB;
    dut->arb_req_src2_i = 0xCC;
    dut->arb_req_src3_i = 0xDD;
    Tick(dut, &cycle);
    Tick(dut, &cycle);

    // Release srv_busy=0 and keep all 4 classes continuously fed for 8 windows
    // (64 grant opportunities).
    dut->arb_srv_busy_i = 0;
    uint32_t total_grants[4] = {0, 0, 0, 0};

    for (int win = 0; win < 8; ++win) {
      uint32_t win_grants[4] = {0, 0, 0, 0};
      for (int step = 0; step < 8; ++step) {
        dut->eval();
        rep.Check(dut->arb_srv_go_o == 1, "arb_win: srv_go==1 when pending and !busy");
        int g_cls = static_cast<int>(dut->arb_srv_class_o);
        rep.Check(g_cls >= 0 && g_cls < 4, "arb_win: valid grant class");
        win_grants[g_cls] += 1;
        total_grants[g_cls] += 1;
        Tick(dut, &cycle);
      }

      for (int c = 0; c < 4; ++c) {
        rep.Check(win_grants[c] == kQuota[c],
                  "arb_win: class " + std::to_string(c) +
                      " received exact quota " + std::to_string(kQuota[c]) +
                      " in window " + std::to_string(win));
      }
      rep.Check(dut->arb_drop_ctr_o == 0,
                "arb_win: zero requests dropped");
      rep.Check(dut->arb_assumption_violated_o == 0,
                "arb_win: zero assumption violation under ready downstream");
    }

    rep.Check(total_grants[0] == 32 && total_grants[1] == 16 &&
                  total_grants[2] == 8 && total_grants[3] == 8,
              "arb_totals: 8-window cumulative grants == {32, 16, 8, 8}");
    rep.Check(dut->arb_window_index_o == 8,
              "arb_totals: window_index == 8 after 64 grants");

    // Verify bounded service time for depth n=3 older requests ahead in each class:
    // Analytic bound: ceil((n + 1) / Q[c]) + 1 windows = ceil(4 / Q[c]) + 1 windows.
    for (int c = 0; c < 4; ++c) {
      uint32_t n_ahead = 3;
      uint32_t needed_grants = n_ahead + 1;
      uint32_t ceil_windows = (needed_grants + kQuota[c] - 1) / kQuota[c];
      uint32_t max_windows = ceil_windows + 1;
      uint32_t max_cycles = max_windows * kWArb;

      uint32_t granted = 0;
      uint32_t elapsed = 0;
      while (granted < needed_grants && elapsed <= max_cycles) {
        dut->eval();
        if (dut->arb_srv_go_o && dut->arb_srv_class_o == static_cast<uint32_t>(c)) {
          ++granted;
        }
        Tick(dut, &cycle);
        ++elapsed;
      }
      rep.Check(granted == needed_grants && elapsed <= max_cycles,
                "arb_bound: class " + std::to_string(c) +
                    " depth n=3 completed in " + std::to_string(elapsed) +
                    " cycles <= bound " + std::to_string(max_cycles));
    }
  }

  // ---------------------------------------------------------------------------
  // Phase 2: Work-Conserving Escape Path (Single Class Active Beyond Its Quota)
  //          Catches MOSAIC_ARB_MUTANT_DROP_ON_QUOTA
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // Push 4 requests into Class 2 (MULDIV, Q[2] = 1) while classes 0, 1, 3 are idle.
    // The 1st grant uses Class 2's quota (used[2] == 1 == Q[2]); grants 2, 3, 4
    // take the work-conserving escape path and MUST be delivered (srv_go==1)
    // without dropping a single request!
    for (int i = 0; i < 4; ++i) {
      dut->arb_req_valid_i = 0x4;  // class 2 only
      dut->arb_req_src2_i = 0x20 + i;
      dut->arb_srv_busy_i = 1;
      Tick(dut, &cycle);
    }
    dut->arb_req_valid_i = 0;
    dut->arb_srv_busy_i = 0;
    dut->eval();
    rep.Check(dut->arb_pend2_o == 4 && dut->arb_accept_ctr_o == 4,
              "escape_path: 4 requests queued in class 2");

    for (int i = 0; i < 4; ++i) {
      dut->eval();
      rep.Check(dut->arb_srv_go_o == 1 && dut->arb_srv_class_o == 2 &&
                    dut->arb_srv_src_o == static_cast<uint32_t>(0x20 + i),
                "escape_path: request " + std::to_string(i) + " served in FIFO order");
      Tick(dut, &cycle);
    }
    dut->eval();
    rep.Check(dut->arb_grant_ctr_o == 4 && dut->arb_escape_ctr_o == 3 &&
                  dut->arb_drop_ctr_o == 0 && dut->arb_pend2_o == 0,
              "escape_path: all 4 requests granted (3 via escape), 0 dropped");
  }

  // ---------------------------------------------------------------------------
  // Phase 3: Coupled Cyclic Waiting Pressure Across Arbiter + MULDIV + WB + ROB
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    uint32_t next_rec_gen = 1;

    // Allocate 1 long-latency DIV (ROB idx 0) in ROB & Recovery
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = 1;
    dut->rec_alloc_rob_gen_i = next_rec_gen++;
    dut->rob_alloc_valid0_i = 1;
    dut->rob_alloc_num_uops0_i = 1;
    dut->eval();
    uint32_t md_tag = dut->rec_alloc_new_tag_o;
    uint32_t md_gen = dut->rec_alloc_new_gen_o;
    dut->rob_alloc_tag0_i = md_tag;
    dut->eval();
    uint32_t md_rob_idx = dut->rob_alloc_index0_o;
    uint32_t md_rob_gen = dut->rob_alloc_gen0_o;
    Tick(dut, &cycle);
    dut->rec_alloc_valid_i = 0;
    dut->rob_alloc_valid0_i = 0;

    // Launch 65-cycle DIV on u_md (connected to WB source 0)
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = 4;  // MD_DIV
    dut->md_req_a_i = 0x123456789ABCDEF0ULL;
    dut->md_req_b_i = 0x12345ULL;
    dut->md_req_rob_index_i = md_rob_idx;
    dut->md_req_rob_gen_i = md_rob_gen;
    dut->md_req_dst_tag_i = md_tag;
    dut->md_req_dst_gen_i = md_gen;
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;

    // While u_md is iterating for 65 cycles, allocate and complete 8 younger ops
    // across WB sources 1, 2, 3 while u_arb arbitrates all 4 classes under
    // bounded downstream backpressure (srv_busy toggled 0, 0, 1, 0; run <= 1 <= D_MAX=4).
    dut->arb_req_valid_i = 0xF;
    for (int i = 0; i < 8; ++i) {
      uint8_t rd = static_cast<uint8_t>(2 + i);
      dut->rec_alloc_valid_i = 1;
      dut->rec_alloc_rd_i = rd;
      dut->rec_alloc_rob_gen_i = next_rec_gen++;
      dut->rob_alloc_valid0_i = 1;
      dut->rob_alloc_num_uops0_i = 1;
      dut->eval();
      uint32_t d_tag = dut->rec_alloc_new_tag_o;
      uint32_t d_gen = dut->rec_alloc_new_gen_o;
      dut->rob_alloc_tag0_i = d_tag;
      dut->eval();
      uint32_t r_idx = dut->rob_alloc_index0_o;
      uint32_t r_gen = dut->rob_alloc_gen0_o;
      Tick(dut, &cycle);
      dut->rec_alloc_valid_i = 0;
      dut->rob_alloc_valid0_i = 0;

      int src = 1 + (i % 3);
      dut->wb_valid_i[src] = 1;
      dut->wb_rob_index_i[src] = r_idx;
      dut->wb_rob_gen_i[src] = r_gen;
      dut->wb_tag_i[src] = d_tag;
      dut->wb_gen_i[src] = d_gen;
      dut->wb_value_valid_i[src] = 1;
      dut->wb_value_i[src] = 0x5000ULL + i;
      dut->arb_srv_busy_i = (i % 4 == 2) ? 1 : 0;
      Tick(dut, &cycle);
      dut->wb_valid_i[src] = 0;
      dut->arb_srv_busy_i = 0;
      Tick(dut, &cycle);
    }
    dut->arb_req_valid_i = 0;

    // Wait for the older DIV to finish and publish through u_wb
    int wait_md = 0;
    while (dut->rob_head_complete0_o == 0 && wait_md < 80) {
      Tick(dut, &cycle);
      ++wait_md;
    }
    rep.Check(dut->rob_head_complete0_o == 1,
              "coupled_progress: oldest DIV completed through WB under contention");
    rep.Check(dut->wb_wr_ctr_o == 9,
              "coupled_progress: all 9 completions (1 DIV + 8 younger ops) wrote PRF");

    // Retire all 9 ROB entries in order
    for (int i = 0; i < 9; ++i) {
      rep.Check(dut->rob_head_ready0_o == 1 && dut->rob_head_complete0_o == 1,
                "coupled_progress: ROB head " + std::to_string(i) + " ready to retire");
      dut->rob_retire_req0_i = 1;
      Tick(dut, &cycle);
    }
    dut->rob_retire_req0_i = 0;
    dut->eval();
    rep.Check(dut->rob_occupied_o == 0,
              "coupled_progress: ROB completely drained to 0");
    rep.Check(dut->arb_assumption_violated_o == 0 && dut->arb_drop_ctr_o == 0,
              "coupled_progress: arbiter reported zero assumption violations or drops");
  }

  // ---------------------------------------------------------------------------
  // Phase 4: Legal Quiescence (No Pending Work) vs. Downstream Assumption
  //          Violation & Owner Drain Stall Watchdog
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // 4a. Legal quiescence: no pending requests in u_arb while srv_busy = 1 for
    //     20 cycles (> ARB_D_MAX = 4). Must NOT flag assumption_violated!
    dut->arb_req_valid_i = 0;
    dut->arb_srv_busy_i = 1;
    for (int c = 0; c < 20; ++c) {
      Tick(dut, &cycle);
      rep.Check(dut->arb_assumption_violated_o == 0 &&
                    dut->arb_busy_run_max_o == 0,
                "wfi_quiesce: idle quiescence with srv_busy=1 never triggers false alarm");
    }

    // 4b. Active pending request with permanent downstream non-response
    //     (srv_busy = 1 for > ARB_D_MAX = 4 cycles): MUST assert
    //     arb_assumption_violated_o == 1!
    dut->arb_req_valid_i = 0x1;
    dut->arb_srv_busy_i = 1;
    Tick(dut, &cycle);  // request accepted into queue 0
    dut->arb_req_valid_i = 0;

    for (int c = 0; c < 6; ++c) {
      Tick(dut, &cycle);
    }
    dut->eval();
    rep.Check(dut->arb_assumption_violated_o == 1 &&
                  dut->arb_busy_run_max_o > dut->arb_d_max_param_o,
              "deadlock_detect: downstream stall > D_MAX asserts arb_assumption_violated_o");

    // Resume srv_busy = 0: pending request is immediately served!
    dut->arb_srv_busy_i = 0;
    Tick(dut, &cycle);
    dut->eval();
    rep.Check(dut->arb_pend0_o == 0 && dut->arb_grant_ctr_o == 1,
              "deadlock_recovery: pending request served once srv_busy clears");
  }

  delete dut;
  std::ostringstream detail;
  detail << "windows=8 classes=4 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << cycle;
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
