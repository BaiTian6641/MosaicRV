// ============================================================================
// tb_wb.cpp -- CASE=wb.same_bank_many_producers, work package I-026.
//
// The DUT is a *pair*: `mosaic_wb_arbiter` decides what may become durable and
// `mosaic_prf` is where "durable" has to mean something. Neither is its own
// oracle. The driver is the environment the arbiter runs in -- rename's
// writeback rule, the ROB's identity-liveness rule and an independent
// comparison of the arbiter's presentation against what the contract says it
// must be, on every cycle. That environment is shared with the arity-matrix
// driver and lives in wb_env.h; this file is the registered case's own main:
// geometry, the single-pair port binding, the phase list and the report.
//
// The case drives the three register-writing producer ports (the two cluster
// ALUs and the shared MUL/DIV slot) and holds the completion-mux port idle --
// as it always has -- so the source-arity parameter is exercised at its default
// here and at arities 3..6 by the matrix driver.
//
// ------------------------------------------------------------------ the proof
//
//   1. same-bank serialisation without loss   two completions offered in one
//      cycle, one per cluster, whose destinations share a bank. Both are
//      captured (`prod_ready` high, nothing refused), both are written to the
//      PRF, `o_wr_ctr` advances by exactly two, `o_collision_ctr` by at least
//      one, and each offered value is read back out of the register file with
//      its own (tag, generation). Every offered completion appears exactly once.
//
//   2. never woken before durable   combinationally, in every cycle: a wakeup
//      is only ever published in the same cycle the register file's write port
//      presents that exact (tag, generation, value) with `wr_en` and
//      `wr_gen_valid` set for the tag's home bank, *and* the completion was
//      accepted by the rename port. `wu_valid` without `prf_wr_en` for the
//      value's bank, or without `ren_wb_accepted`, is the failure.
//
//   3. a stale result changes nothing and is counted   a completion whose
//      destination generation is not the tag's current one raises
//      `o_stale_ctr`, does not raise `o_wr_ctr`, presents no PRF write and no
//      wakeup, and leaves the register file's contents bit-for-bit unchanged.
//
//   4. a duplicate producer writes once   the same (tag, generation) offered a
//      second time raises `o_dup_ctr`, does not write, and the register file
//      still holds the *first* value.
//
//   5. sustained contention           48 completions through all three producer
//      ports, offered on every port the arbiter will take, over a tag order that
//      makes same-bank pairs constant. Every one is taken and published, every
//      register-writing one is durable at its own generation, the collision
//      counter advances, and two no-destination completions are published inside
//      the traffic.
//
//   6. generation wrap                a full sweep of the 7-bit generation space
//      (0..127) on one tag, then 127 -> 0, writing and reading back at every
//      generation; the ready table is asked for the current and the previous
//      generation after every write. An 8-bit wire generation is offered too, to
//      prove the 8th bit is counted rather than dropped.
//
//   7. every bank busy                one completion per producer in a cycle,
//      twice, with home banks covering all four; the write is durable in each
//      bank and the per-cycle comparison proves exactly one bank -- the
//      selected destination's home bank -- is written per cycle.
//
//   8. the consumer reads it back     the cycle *after* the wakeup, the woken
//      (tag, generation) is read back out of the elaborated register file and
//      must hold the woken value with no generation mismatch. This is the
//      "value is visible when ready" claim observed in time rather than argued
//      from the write port.
//
// plus the ready-table query: `q_written` is 1 for the written (tag, generation)
// and 0 for the same tag at another generation and for an unwritten tag, and the
// corroboration phases: a discarded macro's completion (rob-dead-identity) and a
// store's destination-less completion (no-destination).
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <string>

#include "Vmosaic_wb_arbiter_tb.h"
#include "sim_common.h"
#include "wb_env.h"

namespace {

// One instance's driver-facing ports, bound straight from the single-pair top.
// The pointer arrays collapse the per-bank flattened ports of the wrapper into
// indexed slots, so the shared Harness never re-derives a bank decode.
wb::Ports BindPorts(Vmosaic_wb_arbiter_tb& d) {
  wb::Ports p{};
  p.wb_valid = d.wb_valid_i.data();
  p.rob_index = d.wb_rob_index_i.data();
  p.rob_gen = d.wb_rob_gen_i.data();
  p.uop_index = d.wb_uop_index_i.data();
  p.tag = d.wb_tag_i.data();
  p.gen = d.wb_gen_i.data();
  p.x0 = d.wb_x0_i.data();
  p.value_valid = d.wb_value_valid_i.data();
  p.value = d.wb_value_i.data();
  p.exc_valid = d.wb_exc_valid_i.data();
  p.is_store = d.wb_is_store_i.data();
  p.is_load = d.wb_is_load_i.data();
  p.ready = d.wb_ready_o.data();

  p.ren_accepted = &d.ren_wb_accepted_i;
  p.ren_stale = &d.ren_wb_stale_i;
  p.ren_duplicate = &d.ren_wb_duplicate_i;
  p.rob_accepted = &d.rob_cmp_accepted_i;
  p.rob_duplicate = &d.rob_cmp_duplicate_i;
  p.rob_stale = &d.rob_cmp_stale_i;
  p.rob_bad_uop = &d.rob_cmp_bad_uop_i;

  p.q_valid = &d.q_valid_i;
  p.q_tag[0] = &d.q_tag0_i;
  p.q_tag[1] = &d.q_tag1_i;
  p.q_tag[2] = &d.q_tag2_i;
  p.q_gen[0] = &d.q_gen0_i;
  p.q_gen[1] = &d.q_gen1_i;
  p.q_gen[2] = &d.q_gen2_i;
  p.q_written = &d.q_written_o;

  p.stash_rd = d.stash_rd_i.data();
  p.stash_valid = d.stash_valid_o.data();
  p.stash_value = d.stash_value_o.data();

  p.prf_rd_valid = &d.prf_rd_valid_i;
  p.prf_rd_tag[0] = &d.prf_rd_tag0_i;
  p.prf_rd_tag[1] = &d.prf_rd_tag1_i;
  p.prf_rd_tag[2] = &d.prf_rd_tag2_i;
  p.prf_rd_tag[3] = &d.prf_rd_tag3_i;
  p.prf_rd_gen[0] = &d.prf_rd_gen0_i;
  p.prf_rd_gen[1] = &d.prf_rd_gen1_i;
  p.prf_rd_gen[2] = &d.prf_rd_gen2_i;
  p.prf_rd_gen[3] = &d.prf_rd_gen3_i;

  p.prf_rsp_valid = &d.prf_rsp_valid_o;
  p.prf_rsp_tag[0] = &d.prf_rsp_tag0_o;
  p.prf_rsp_tag[1] = &d.prf_rsp_tag1_o;
  p.prf_rsp_tag[2] = &d.prf_rsp_tag2_o;
  p.prf_rsp_tag[3] = &d.prf_rsp_tag3_o;
  p.prf_rsp_gen[0] = &d.prf_rsp_gen0_o;
  p.prf_rsp_gen[1] = &d.prf_rsp_gen1_o;
  p.prf_rsp_gen[2] = &d.prf_rsp_gen2_o;
  p.prf_rsp_gen[3] = &d.prf_rsp_gen3_o;
  p.prf_rsp_data[0] = &d.prf_rsp_data0_o;
  p.prf_rsp_data[1] = &d.prf_rsp_data1_o;
  p.prf_rsp_data[2] = &d.prf_rsp_data2_o;
  p.prf_rsp_data[3] = &d.prf_rsp_data3_o;
  p.prf_rsp_gen_mismatch = &d.prf_rsp_gen_mismatch_o;
  p.prf_rsp_never_written = &d.prf_rsp_never_written_o;

  p.prf_wr_en[0] = &d.prf_wr_en0_o;
  p.prf_wr_en[1] = &d.prf_wr_en1_o;
  p.prf_wr_en[2] = &d.prf_wr_en2_o;
  p.prf_wr_en[3] = &d.prf_wr_en3_o;
  p.prf_wr_gen_valid[0] = &d.prf_wr_gen_valid0_o;
  p.prf_wr_gen_valid[1] = &d.prf_wr_gen_valid1_o;
  p.prf_wr_gen_valid[2] = &d.prf_wr_gen_valid2_o;
  p.prf_wr_gen_valid[3] = &d.prf_wr_gen_valid3_o;
  p.prf_wr_tag[0] = &d.prf_wr_tag0_o;
  p.prf_wr_tag[1] = &d.prf_wr_tag1_o;
  p.prf_wr_tag[2] = &d.prf_wr_tag2_o;
  p.prf_wr_tag[3] = &d.prf_wr_tag3_o;
  p.prf_wr_gen[0] = &d.prf_wr_gen0_o;
  p.prf_wr_gen[1] = &d.prf_wr_gen1_o;
  p.prf_wr_gen[2] = &d.prf_wr_gen2_o;
  p.prf_wr_gen[3] = &d.prf_wr_gen3_o;
  p.prf_wr_data[0] = &d.prf_wr_data0_o;
  p.prf_wr_data[1] = &d.prf_wr_data1_o;
  p.prf_wr_data[2] = &d.prf_wr_data2_o;
  p.prf_wr_data[3] = &d.prf_wr_data3_o;

  p.ren_wb_valid = &d.ren_wb_valid_o;
  p.ren_wb_tag = &d.ren_wb_tag_o;
  p.ren_wb_gen = &d.ren_wb_gen_o;
  p.rob_cmp_valid = &d.rob_cmp_valid_o;
  p.rob_cmp_index = &d.rob_cmp_index_o;
  p.rob_cmp_gen = &d.rob_cmp_gen_o;
  p.rob_cmp_uop = &d.rob_cmp_uop_o;
  p.rob_cmp_exc = &d.rob_cmp_exc_o;
  p.wu_valid = &d.wu_valid_o;
  p.wu_tag = &d.wu_tag_o;
  p.wu_gen = &d.wu_gen_o;
  p.wu_val = &d.wu_val_o;
  p.pub_valid = &d.o_pub_valid_o;
  p.pub_index = &d.o_pub_index_o;
  p.pub_gen = &d.o_pub_gen_o;
  p.pub_value = &d.o_pub_value_o;

  p.ctr_wr = &d.o_wr_ctr_o;
  p.ctr_wake = &d.o_wake_ctr_o;
  p.ctr_stale = &d.o_stale_ctr_o;
  p.ctr_dup = &d.o_dup_ctr_o;
  p.ctr_rob_stale = &d.o_rob_stale_ctr_o;
  p.ctr_rob_dup = &d.o_rob_dup_ctr_o;
  p.ctr_rob_ok = &d.o_rob_ok_ctr_o;
  p.ctr_collision = &d.o_collision_ctr_o;
  p.ctr_drop = &d.o_drop_ctr_o;
  p.ctr_pub = &d.o_pub_ctr_o;
  p.ctr_wide_gen = &d.o_wide_gen_ctr_o;
  p.ctr_rob_bad = &d.o_rob_bad_ctr_o;
  p.ctr_store = &d.o_store_ctr_o;
  p.ctr_load = &d.o_load_ctr_o;
  return p;
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_wb_arbiter_tb dut;

  std::string detail;
  bool passed = true;
  try {
    // The geometry outputs are constants derived from the instance parameters, so
    // one evaluation is enough to read them and no reset is needed first. The
    // contract relationships (4 banks, clog2 generation, ROB span) are checked
    // by the shared environment.
    const wb::Geometry g = wb::CheckGeometry(dut);

    // This case exists for the three register-writing producers; the completion
    // arity must carry at least those, and the export names what was built.
    const uint32_t sources = dut.o_sources_o;
    wb::Require(sources >= 3, "geometry",
            "the registered case drives three producer ports, the DUT reports " +
                std::to_string(sources) + " completion sources");
    const uint32_t used_ports = 3;

    wb::Harness<Vmosaic_wb_arbiter_tb> harness(&dut, BindPorts(dut), &clk, sources,
                                               used_ports, options.max_cycles);
    harness.Configure(g.banks, g.pgen_w, g.igen_w,
                      static_cast<uint32_t>(dut.stash_rd_i.size()));

    harness.Phase("reset-state");
    wb::PhaseResetState(&harness);

    harness.Phase("same-bank-many-producers");
    wb::PhaseSameBank(&harness);

    harness.Phase("stale-result");
    wb::PhaseStale(&harness);

    harness.Phase("duplicate-producer");
    wb::PhaseDuplicate(&harness);

    harness.Phase("rob-dead-identity");
    wb::PhaseRobStale(&harness);

    harness.Phase("no-destination-completion");
    wb::PhaseNoDestination(&harness);

    harness.Phase("ready-table");
    wb::PhaseReadyTable(&harness);

    harness.Phase("sustained-contention");
    wb::PhaseSustained(&harness);

    harness.Phase("generation-wrap");
    wb::PhaseGenerationWrap(&harness);

    harness.Phase("all-banks-busy");
    wb::PhaseAllBanks(&harness);

    harness.Phase("post-wakeup-read");
    wb::PhasePostWakeupRead(&harness);

    // Conservation over the whole run, stated once in the shared environment.
    const wb::Tally& t = harness.Totals();
    wb::CheckConservation(t);

    detail = "completion path holds: " + std::to_string(harness.comparisons()) +
             " cycle comparisons over " + std::to_string(harness.cycles()) +
             " cycles; offered=" + std::to_string(t.offered) +
             " published=" + std::to_string(t.published) +
             " writes=" + std::to_string(t.written) +
             " wakeups=" + std::to_string(t.wakeups) +
             " stale=" + std::to_string(t.stale) +
             " duplicate=" + std::to_string(t.duplicate) +
             " rob_stale=" + std::to_string(t.rob_stale) +
             " no_dst=" + std::to_string(t.nodst) +
             " wide_gen=" + std::to_string(t.wide_gen) +
             " collisions=" + std::to_string(t.collisions) + " seed " +
             std::to_string(options.seed);
  } catch (const wb::Failure& f) {
    reporter.Mismatch(f.what, "contract holds", "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation in any phase");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
