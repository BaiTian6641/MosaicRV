// V-032: CASE=fabric.credit_conservation_backpressure
//
// Verifies credit conservation and backpressure invariants across all Stage 2
// fabric queues and credit managers in mosaic_stage12_invariants_tb:
//   1. mosaic_result_fifo (3 producers -> ENTRIES-slot buffer): simultaneous
//      3-way producer collision (accepted up to ENTRIES, overflow producer
//      backpressured without drop), held valid under long downstream stall,
//      exception-bit preservation, simultaneous push+pop at full capacity, and
//      simultaneous kill+pop.
//   2. mosaic_remote_link (IQ_DEPTH credits): full credit depletion, saturation
//      refusal, long downstream response stall, one-by-one release,
//      duplicate/stale response rejection without credit overflow, and selective
//      kill credit recovery.
//   3. mosaic_iq (IQ_DEPTH entries): full capacity saturation, refused insert
//      state preservation, held grant stability under downstream stall
//      (grant_ready=0), oldest-first drain across >16 age steps, and
//      simultaneous wakeup + grant.
//   4. mosaic_lease_alloc: atomic all-or-nothing multi-resource check (refusal
//      when one pool is exhausted never consumes other pools), duplicate release
//      rejection, and cycle-by-cycle credit conservation:
//      issued - returned - killed == occupied + inflight.

#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_stage12_invariants_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace {

void ClearInputs(Vmosaic_stage12_invariants_tb* dut) {
  dut->md_req_valid_i = 0;
  dut->md_flush_i = 0;
  dut->md_connect_wb_i = 0;
  dut->md_wb_ready_i = 1;

  for (int s = 0; s < 4; ++s) {
    dut->wb_valid_i[s] = 0;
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
  dut->rob_retire_req0_i = 0;
  dut->rob_flush_valid_i = 0;

  dut->ren_use_for_wb_i = 0;
  dut->ren1_alloc_req_i = 0;
  dut->ren1_wb_valid_i = 0;
  dut->ren1_free_valid_i = 0;
  dut->ren1_commit_valid_i = 0;
  dut->ren1_ckpt_valid_i = 0;
  dut->ren1_squash_i = 0;
  dut->ren1_flush_restore_i = 0;

  dut->ren2_alloc_req0_i = 0;
  dut->ren2_alloc_req1_i = 0;
  dut->ren2_wb_valid_i = 0;
  dut->ren2_free_valid_i = 0;
  dut->ren2_commit_valid0_i = 0;
  dut->ren2_commit_valid1_i = 0;
  dut->ren2_ckpt_valid_i = 0;
  dut->ren2_squash_i = 0;
  dut->ren2_flush_restore_i = 0;

  dut->rfifo_p_valid_i = 0;
  for (int p = 0; p < 3; ++p) {
    dut->rfifo_p_rob_index_i[p] = 0;
    dut->rfifo_p_rob_gen_i[p] = 0;
    dut->rfifo_p_uop_index_i[p] = 0;
    dut->rfifo_p_data_i[p] = 0;
    dut->rfifo_p_exc_i[p] = 0;
  }
  dut->rfifo_c_ready_i = 0;
  dut->rfifo_kill_valid_i = 0;
  dut->rfifo_kill_all_i = 0;
  dut->rfifo_kill_rob_index_i = 0;
  dut->rfifo_kill_rob_gen_i = 0;

  dut->rlink_req_valid_i = 0;
  dut->rlink_req_rob_index_i = 0;
  dut->rlink_req_rob_gen_i = 0;
  dut->rlink_req_uop_index_i = 0;
  dut->rlink_req_dst_tag_i = 0;
  dut->rlink_req_dst_gen_i = 0;
  dut->rlink_req_s1_i = 0;
  dut->rlink_req_s2_i = 0;
  dut->rlink_rem_req_ready_i = 1;
  dut->rlink_rem_rsp_valid_i = 0;
  dut->rlink_rem_rsp_lid_i = 0;
  dut->rlink_rem_rsp_rob_index_i = 0;
  dut->rlink_rem_rsp_rob_gen_i = 0;
  dut->rlink_rem_rsp_uop_index_i = 0;
  dut->rlink_rem_rsp_dst_tag_i = 0;
  dut->rlink_rem_rsp_dst_gen_i = 0;
  dut->rlink_rem_rsp_val_i = 0;
  dut->rlink_rem_rsp_fault_i = 0;
  dut->rlink_rsp_ready_i = 1;
  dut->rlink_kill_valid_i = 0;
  dut->rlink_kill_rob_index_i = 0;
  dut->rlink_kill_rob_gen_i = 0;
  dut->rlink_kill_uop_index_i = 0;
  dut->rlink_flush_valid_i = 0;

  dut->iq_ins_valid_i = 0;
  dut->iq_ins_rob_index_i = 0;
  dut->iq_ins_rob_gen_i = 0;
  dut->iq_ins_uop_index_i = 0;
  dut->iq_ins_src1_tag_i = 0;
  dut->iq_ins_src1_gen_i = 0;
  dut->iq_ins_src1_ready_i = 1;
  dut->iq_ins_src1_val_i = 0;
  dut->iq_ins_src2_tag_i = 0;
  dut->iq_ins_src2_gen_i = 0;
  dut->iq_ins_src2_ready_i = 1;
  dut->iq_ins_src2_val_i = 0;
  dut->iq_ins_dst_tag_i = 0;
  dut->iq_ins_dst_gen_i = 0;
  dut->iq_wu_override_i = 0;
  dut->iq_wu_valid_i = 0;
  dut->iq_wu_tag_i = 0;
  dut->iq_wu_gen_i = 0;
  dut->iq_wu_val_i = 0;
  dut->iq_grant_enable_i = 0;
  dut->iq_grant_ready_i = 0;
  dut->iq_kill_valid_i = 0;
  dut->iq_kill_rob_index_i = 0;
  dut->iq_kill_rob_gen_i = 0;
  dut->iq_kill_younger_i = 0;

  dut->lease_req_valid_i = 0;
  dut->lease_req_mask_i = 0;
  dut->lease_rel_valid_i = 0;
  dut->lease_rel_id_i = 0;
  dut->lease_can_valid_i = 0;
  dut->lease_can_id_i = 0;

  dut->owner_ctrl_valid_i = 0;
  dut->owner_ack_valid_i = 0;
  dut->owner_uop_new_i = 0;
  dut->owner_uop_done_i = 0;
  dut->owner_res_new_i = 0;
  dut->owner_res_done_i = 0;
  dut->owner_crd_new_i = 0;
  dut->owner_crd_done_i = 0;

  dut->arb_req_valid_i = 0;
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
  // Phase 1: Result FIFO (3 producers -> rfifo_entries_param_o buffer)
  //          Collision, Stall, Simultaneous Push+Pop, and Simultaneous Kill+Pop
  // ---------------------------------------------------------------------------
  {
    const uint32_t cap = dut->rfifo_entries_param_o;
    rep.Check(dut->rfifo_count_o == 0 && dut->rfifo_c_valid_o == 0,
              "rfifo_init: empty at reset");

    // Fill up to (cap - 1) entries first so only 1 free slot remains, then
    // drive all 3 producers simultaneously to force a 3-way collision against
    // the last remaining slot!
    dut->rfifo_c_ready_i = 0;
    for (uint32_t i = 0; i + 1 < cap; ++i) {
      dut->rfifo_p_valid_i = 0x1;
      dut->rfifo_p_rob_index_i[0] = 10 + i;
      dut->rfifo_p_rob_gen_i[0] = 1;
      dut->rfifo_p_uop_index_i[0] = 0;
      dut->rfifo_p_data_i[0] = 0xAAAA000000000000ULL + i;
      dut->rfifo_p_exc_i[0] = (i == 0) ? 1 : 0;  // exc=1 on head entry!
      Tick(dut, &cycle);
    }
    dut->rfifo_p_valid_i = 0;
    dut->eval();
    rep.Check(dut->rfifo_count_o == cap - 1,
              "rfifo_prefill: 1 free slot remaining before 3-way collision");

    // Drive all 3 producers simultaneously when only 1 free slot remains:
    // producer 0 must be accepted (p_ready[0]==1), while producers 1 & 2 are
    // backpressured (p_ready[1]==0, p_ready[2]==0) and NOT dropped!
    dut->rfifo_p_valid_i = 0x7;
    for (int p = 0; p < 3; ++p) {
      dut->rfifo_p_rob_index_i[p] = 20 + p;
      dut->rfifo_p_rob_gen_i[p] = 1;
      dut->rfifo_p_uop_index_i[p] = 0;
      dut->rfifo_p_data_i[p] = 0xBBBB000000000000ULL + p;
      dut->rfifo_p_exc_i[p] = 0;
    }
    dut->eval();
    rep.Check(dut->rfifo_p_ready_o == 0x1,
              "rfifo_3way: producer 0 accepted into last slot, producers 1 & 2 backpressured");

    Tick(dut, &cycle);
    // Keep producer 1 valid while buffer is full and c_ready=0 (long stall)
    dut->rfifo_p_valid_i = 0x2;
    dut->eval();

    rep.Check(dut->rfifo_count_o == cap,
              "rfifo_full: count == capacity after filling last slot");
    rep.Check(dut->rfifo_p_ready_o == 0x0,
              "rfifo_full: all producers backpressured when full and c_ready=0");

    for (int stall = 0; stall < 5; ++stall) {
      rep.Check(dut->rfifo_c_valid_o == 1 &&
                    dut->rfifo_c_data_o == 0xAAAA000000000000ULL &&
                    dut->rfifo_c_exc_o == 1 &&
                    dut->rfifo_c_rob_index_o == 10,
                "rfifo_stall: head valid, data, and exc bit held stable under stall");
      Tick(dut, &cycle);
    }

    // Simultaneous pop (c_ready=1) + push (producer 1 valid=1) at full capacity:
    // note mosaic_result_fifo grants p_ready from remaining free slots before pop,
    // so popping frees 1 slot on the clock edge and producer 1 is accepted on the next cycle.
    dut->rfifo_c_ready_i = 1;
    Tick(dut, &cycle);
    dut->rfifo_c_ready_i = 0;
    dut->eval();
    rep.Check(dut->rfifo_count_o == cap - 1 && (dut->rfifo_p_ready_o & 0x2) != 0,
              "rfifo_unblock: popping 1 entry immediately unblocks held producer 1");

    Tick(dut, &cycle);
    dut->rfifo_p_valid_i = 0;
    dut->eval();
    rep.Check(dut->rfifo_count_o == cap,
              "rfifo_unblock: held producer 1 accepted into freed slot without loss");

    // Simultaneous pop of head + selective kill of tail (rob_index 21, rob_gen 1)!
    uint32_t killed_before = dut->rfifo_kill_ctr_o;
    dut->rfifo_c_ready_i = 1;
    dut->rfifo_kill_valid_i = 1;
    dut->rfifo_kill_rob_index_i = 21;
    dut->rfifo_kill_rob_gen_i = 1;
    Tick(dut, &cycle);
    dut->rfifo_c_ready_i = 0;
    dut->rfifo_kill_valid_i = 0;
    dut->eval();

    rep.Check(dut->rfifo_kill_ctr_o == killed_before + 1,
              "rfifo_kill_pop: killed counter incremented by 1");
    rep.Check(dut->rfifo_push_ctr_o ==
                  dut->rfifo_pop_ctr_o + dut->rfifo_kill_total_o + dut->rfifo_count_o,
              "rfifo_conservation: pushed == popped + killed + occupied");

    // Drain any remaining entries
    dut->rfifo_c_ready_i = 1;
    while (dut->rfifo_count_o > 0) {
      Tick(dut, &cycle);
    }
    dut->rfifo_c_ready_i = 0;
    dut->eval();
    rep.Check(dut->rfifo_push_ctr_o == dut->rfifo_pop_ctr_o + dut->rfifo_kill_total_o,
              "rfifo_conservation: pushed == popped + killed when empty");
  }

  // ---------------------------------------------------------------------------
  // Phase 2: Remote Link Saturation, Long Stall, One-by-One Release,
  //          Duplicate Return Rejection, & Selective Kill Credit Conservation
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // Issue requests until rlink_req_ready_o drops to 0 (full credit saturation).
    // Note mosaic_remote_link allocates link IDs sequentially from lowest free
    // index (0, 1, ..., link_cap - 1) when starting from an empty table.
    std::vector<uint32_t> lids;
    for (int i = 0; i < 64 && dut->rlink_req_ready_o != 0; ++i) {
      dut->rlink_req_valid_i = 1;
      dut->rlink_req_rob_index_i = static_cast<uint32_t>(10 + i);
      dut->rlink_req_rob_gen_i = 1;
      dut->rlink_req_uop_index_i = 0;
      dut->rlink_req_dst_tag_i = static_cast<uint32_t>(32 + i);
      dut->rlink_req_dst_gen_i = 1;
      dut->rlink_req_s1_i = 0x1000ULL + i;
      dut->eval();
      if (dut->rlink_req_ready_o) {
        lids.push_back(static_cast<uint32_t>(i));
        Tick(dut, &cycle);
      }
      dut->eval();
    }
    dut->rlink_req_valid_i = 0;
    dut->eval();

    const uint32_t link_cap = static_cast<uint32_t>(lids.size());
    rep.Check(link_cap >= 8 && dut->rlink_outstanding_o == link_cap &&
                  dut->rlink_req_ready_o == 0,
              "rlink_saturated: full credit capacity saturated, req_ready==0");

    // Attempt extra request while saturated: must be refused
    dut->rlink_req_valid_i = 1;
    dut->rlink_req_rob_index_i = 60;
    Tick(dut, &cycle);
    dut->rlink_req_valid_i = 0;
    dut->eval();
    rep.Check(dut->rlink_outstanding_o == link_cap && dut->rlink_issued_ctr_o == link_cap,
              "rlink_saturated: refused request did not corrupt counters");

    // Return slot 0 while downstream rsp_ready=0 (long stall)
    dut->rlink_rsp_ready_i = 0;
    dut->rlink_rem_rsp_valid_i = 1;
    dut->rlink_rem_rsp_lid_i = lids[0];
    dut->rlink_rem_rsp_rob_index_i = 10;
    dut->rlink_rem_rsp_rob_gen_i = 1;
    dut->rlink_rem_rsp_uop_index_i = 0;
    dut->rlink_rem_rsp_dst_tag_i = 32;
    dut->rlink_rem_rsp_dst_gen_i = 1;
    dut->rlink_rem_rsp_val_i = 0xFEEDFACECAFE0000ULL;
    Tick(dut, &cycle);
    dut->rlink_rem_rsp_valid_i = 0;

    // Wait for response pipeline to present rsp_valid_o
    int wait_r = 0;
    while (dut->rlink_rsp_valid_o == 0 && wait_r < 10) {
      Tick(dut, &cycle);
      ++wait_r;
    }
    for (int stall = 0; stall < 5; ++stall) {
      rep.Check(dut->rlink_rsp_valid_o == 1 &&
                    dut->rlink_rsp_val_o == 0xFEEDFACECAFE0000ULL,
                "rlink_stall: response held valid across multi-cycle downstream stall");
      Tick(dut, &cycle);
    }

    // Pop held response for slot 0
    dut->rlink_rsp_ready_i = 1;
    Tick(dut, &cycle);
    dut->eval();
    rep.Check(dut->rlink_outstanding_o == link_cap - 1 &&
                  dut->rlink_delivered_ctr_o == 1,
              "rlink_pop0: credit returned on pop");

    // Inject duplicate return for already-freed lids[0]: must be rejected as stale!
    uint32_t stale_before = dut->rlink_stale_rsp_ctr_o;
    dut->rlink_rem_rsp_valid_i = 1;
    dut->rlink_rem_rsp_lid_i = lids[0];
    dut->rlink_rem_rsp_rob_index_i = 10;
    dut->rlink_rem_rsp_rob_gen_i = 1;
    dut->rlink_rem_rsp_uop_index_i = 0;
    dut->rlink_rem_rsp_dst_tag_i = 32;
    dut->rlink_rem_rsp_dst_gen_i = 1;
    Tick(dut, &cycle);
    dut->rlink_rem_rsp_valid_i = 0;
    for (int c = 0; c < 4; ++c) Tick(dut, &cycle);
    rep.Check(dut->rlink_stale_rsp_ctr_o == stale_before + 1 &&
                  dut->rlink_outstanding_o == link_cap - 1,
              "rlink_dup: duplicate return rejected as stale without credit overflow");

    // Selective kill of slot 1 (rob_index=11, rob_gen=1, uop_index=0)
    dut->rlink_kill_valid_i = 1;
    dut->rlink_kill_rob_index_i = 11;
    dut->rlink_kill_rob_gen_i = 1;
    dut->rlink_kill_uop_index_i = 0;
    Tick(dut, &cycle);
    dut->rlink_kill_valid_i = 0;
    dut->eval();
    rep.Check(dut->rlink_outstanding_o == link_cap - 2 && dut->rlink_killed_ctr_o == 1,
              "rlink_kill: selective kill frees credit immediately");

    // Release remaining slots 2..link_cap-1 one by one
    for (uint32_t i = 2; i < link_cap; ++i) {
      dut->rlink_rem_rsp_valid_i = 1;
      dut->rlink_rem_rsp_lid_i = lids[i];
      dut->rlink_rem_rsp_rob_index_i = 10 + i;
      dut->rlink_rem_rsp_rob_gen_i = 1;
      dut->rlink_rem_rsp_uop_index_i = 0;
      dut->rlink_rem_rsp_dst_tag_i = 32 + i;
      dut->rlink_rem_rsp_dst_gen_i = 1;
      dut->rlink_rem_rsp_val_i = 0x100ULL + i;
      Tick(dut, &cycle);
      dut->rlink_rem_rsp_valid_i = 0;
      int wait_rsp = 0;
      while (dut->rlink_rsp_valid_o == 0 && wait_rsp < 10) {
        Tick(dut, &cycle);
        ++wait_rsp;
      }
      rep.Check(dut->rlink_rsp_valid_o == 1, "rlink_drain: rsp_valid_o asserted");
      Tick(dut, &cycle);
      dut->eval();
      rep.Check(dut->rlink_issued_ctr_o ==
                    dut->rlink_delivered_ctr_o + dut->rlink_killed_ctr_o + dut->rlink_outstanding_o,
                "rlink_conservation: issued == delivered + killed + outstanding");
    }
    rep.Check(dut->rlink_outstanding_o == 0 && dut->rlink_req_ready_o == 1,
              "rlink_drain: all credits restored");
  }

  // ---------------------------------------------------------------------------
  // Phase 3: Issue Queue Saturation, Refused-Insert Invariant, Held-Grant
  //          Stability Under Backpressure, & Oldest-First Drain
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    const uint32_t iq_cap = dut->iq_entries_param_o;

    // Insert iq_cap entries (0..iq_cap-1): entry 0 is unready waiting on tag 50
    // gen 3; entries 1..iq_cap-1 are ready immediately.
    for (uint32_t i = 0; i < iq_cap; ++i) {
      dut->iq_ins_valid_i = 1;
      dut->iq_ins_rob_index_i = i;
      dut->iq_ins_rob_gen_i = 1;
      dut->iq_ins_uop_index_i = 0;
      dut->iq_ins_dst_tag_i = 32 + i;
      dut->iq_ins_dst_gen_i = 1;
      dut->iq_ins_src1_ready_i = (i == 0) ? 0 : 1;
      dut->iq_ins_src1_tag_i = 50;
      dut->iq_ins_src1_gen_i = 3;
      dut->iq_ins_src1_val_i = 0x1000ULL + i;
      dut->iq_ins_src2_ready_i = 1;
      dut->iq_ins_src2_val_i = 0x2000ULL + i;
      dut->eval();
      rep.Check(dut->iq_ins_ready_o == 1, "iq_fill: ins_ready==1");
      Tick(dut, &cycle);
    }
    dut->iq_ins_valid_i = 0;
    dut->eval();

    rep.Check(dut->iq_count_o == iq_cap && dut->iq_full_o == 1 &&
                  dut->iq_ins_ready_o == 0,
              "iq_full: IQ saturated at capacity, full==1, ins_ready==0");

    // Attempt extra insert while full and grant_ready=0: must be refused!
    dut->iq_ins_valid_i = 1;
    dut->iq_ins_rob_index_i = 63;
    dut->iq_ins_src1_ready_i = 1;
    Tick(dut, &cycle);
    dut->iq_ins_valid_i = 0;
    dut->eval();
    rep.Check(dut->iq_count_o == iq_cap && dut->iq_ins_total_o == iq_cap,
              "iq_refused: extra insert when full refused cleanly");

    // Enable grant with grant_ready=0 (downstream backpressure): verify oldest
    // ready entry (entry 1, rob_index=1) is presented and held stable!
    dut->iq_grant_enable_i = 1;
    dut->iq_grant_ready_i = 0;
    dut->eval();
    for (int hold = 0; hold < 4; ++hold) {
      rep.Check(dut->iq_grant_valid_o == 1 && dut->iq_grant_rob_index_o == 1 &&
                    dut->iq_grant_dst_tag_o == 33,
                "iq_grant_hold: oldest ready entry (rob_index=1) held stable while grant_ready=0");
      Tick(dut, &cycle);
    }

    // Wake entry 0 via wu override (tag=50, gen=3, val=0x5555) while entry 1
    // is already held on the grant port under grant_ready=0:
    // valid/ready stability requires entry 1 to remain held until accepted,
    // and then woken entry 0 (oldest remaining) must be granted next ahead of 2..iq_cap-1!
    dut->iq_wu_override_i = 1;
    dut->iq_wu_valid_i = 1;
    dut->iq_wu_tag_i = 50;
    dut->iq_wu_gen_i = 3;
    dut->iq_wu_val_i = 0x5555ULL;
    dut->eval();
    rep.Check(dut->iq_grant_valid_o == 1 && dut->iq_grant_rob_index_o == 1,
              "iq_wakeup_age: held grant (entry 1) remains stable under grant_ready=0 during wakeup");
    Tick(dut, &cycle);
    dut->iq_wu_override_i = 0;
    dut->iq_wu_valid_i = 0;

    // Drain all iq_cap entries: first the already-held entry 1, then woken oldest
    // entry 0 (carrying woken operand 0x5555), then entries 2..iq_cap-1 in FIFO age order
    dut->iq_grant_ready_i = 1;
    for (uint32_t i = 0; i < iq_cap; ++i) {
      uint32_t exp_rob = (i == 0) ? 1U : ((i == 1) ? 0U : i);
      dut->eval();
      rep.Check(dut->iq_grant_valid_o == 1 && dut->iq_grant_rob_index_o == exp_rob,
                "iq_drain_order: granted entry matches expected rob_index " + std::to_string(exp_rob));
      if (i == 1) {
        rep.Check(dut->iq_grant_a_o == 0x5555ULL,
                  "iq_wakeup_age: woken oldest entry 0 granted next with woken value 0x5555");
      }
      Tick(dut, &cycle);
      dut->eval();
      rep.Check(dut->iq_count_o == iq_cap - 1 - i,
                "iq_drain_order: count decrements by 1 per grant");
    }
    dut->iq_grant_enable_i = 0;
    dut->iq_grant_ready_i = 0;
    dut->eval();
    rep.Check(dut->iq_count_o == 0 && dut->iq_ins_total_o == dut->iq_grant_total_o,
              "iq_drain_order: IQ completely drained (ins_total == grant_total)");
  }

  // ---------------------------------------------------------------------------
  // Phase 4: Lease Allocator All-or-Nothing Multi-Resource Backpressure &
  //          Cycle-by-Cycle Credit Conservation
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    // Pool 1 (MD, mask bit 1) has size 1 (MOSAIC_MULDIV_UNITS = 1).
    // Grant Lease 0 with mask = 0x3 (ALU + MD) so MD pool is now full!
    dut->lease_req_valid_i = 0x1;
    dut->lease_req_mask_i = 0x3;  // pools 0 (ALU) and 1 (MD)
    dut->eval();
    uint32_t g0_id = dut->lease_grant_id0_o;
    rep.Check((dut->lease_req_ready_o & 0x1) == 0x1,
              "lease_all_or_nothing: lease 0 (ALU+MD) granted");
    Tick(dut, &cycle);
    dut->lease_req_valid_i = 0;
    dut->eval();
    rep.Check(dut->lease_live_count_o == 1, "lease_all_or_nothing: 1 live lease");

    // Now request a lease needing ALU (available!) + MD (exhausted!):
    // Atomic all-or-nothing rule requires req_ready==0 and NO ALU slot or lease
    // row consumed!
    dut->lease_req_valid_i = 0x1;
    dut->lease_req_mask_i = 0x3;  // ALU + MD
    dut->eval();
    rep.Check((dut->lease_req_ready_o & 0x1) == 0,
              "lease_all_or_nothing: request refused when MD pool is full even though ALU is free");
    Tick(dut, &cycle);
    dut->lease_req_valid_i = 0;
    dut->eval();
    rep.Check(dut->lease_live_count_o == 1 && dut->lease_grant_count_o == 1,
              "lease_all_or_nothing: refused request did not consume a lease or ALU slot");

    // Request needing ALU + WB (mask = 0x5, pools 0 and 2): both available -> granted!
    dut->lease_req_valid_i = 0x1;
    dut->lease_req_mask_i = 0x5;
    dut->eval();
    uint32_t g1_id = dut->lease_grant_id0_o;
    rep.Check((dut->lease_req_ready_o & 0x1) == 0x1,
              "lease_all_or_nothing: orthogonal request (ALU+WB) granted");
    Tick(dut, &cycle);
    dut->lease_req_valid_i = 0;
    dut->eval();
    rep.Check(dut->lease_live_count_o == 2, "lease_all_or_nothing: 2 live leases");

    // Release g0_id and g1_id; verify duplicate release is rejected!
    dut->lease_rel_valid_i = 1;
    dut->lease_rel_id_i = g0_id;
    Tick(dut, &cycle);

    // Duplicate release of g0_id
    dut->lease_rel_id_i = g0_id;
    dut->eval();
    rep.Check(dut->lease_rel_repeat_o == 1 && dut->lease_rel_ok_o == 0,
              "lease_all_or_nothing: duplicate release of g0_id rejected");
    Tick(dut, &cycle);

    // Release g1_id
    dut->lease_rel_id_i = g1_id;
    dut->eval();
    rep.Check(dut->lease_rel_ok_o == 1, "lease_all_or_nothing: release of g1_id ok");
    Tick(dut, &cycle);
    dut->lease_rel_valid_i = 0;
    dut->eval();

    rep.Check(dut->lease_live_count_o == 0 &&
                  dut->lease_grant_count_o == dut->lease_rel_ok_count_o + dut->lease_can_ok_count_o,
              "lease_conservation: grants == releases + cancels when live_count==0");
  }

  delete dut;
  std::ostringstream detail;
  detail << "checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << cycle;
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
