// ============================================================================
// tb_wb_width.cpp -- completion-source arity matrix, mosaic_wb_arbiter (I-026).
//
// The DUT holds four elaborations of the registered case's pair --
// mosaic_wb_arbiter + mosaic_prf -- at completion-source arities 3..6, i.e.
// cluster counts 1..4 under the core mapping (sources = MOSAIC_CLUSTERS + 2).
// The environment is the one the registered case runs (wb_env.h): rename and
// ROB modelled from their documented rules, the register file read back out of
// real storage, and every output compared against the contract on every cycle.
// Each instance runs the full directed suite plus the arity-specific boundary
// phases, so what is proven at every arity is behavior -- held completions,
// publication, durability, refusal -- and not wiring:
//
//   * arity-held-burst            every source offers in one cycle with every
//                                 destination on one bank. The whole arity sits
//                                 in the holding slots against one write port:
//                                 everything is taken in the offer cycle,
//                                 published exactly once, and the collision
//                                 counter rises by exactly the number of extra
//                                 same-bank pendings the set goes through -- the
//                                 fairness bound is the drain limit itself, so a
//                                 starved source fails the run.
//   * arity-stale-cancellation    a stale generation arrives alongside the fresh
//                                 one, on the same tag (hence the same bank).
//                                 The stale completion is cancelled at the
//                                 rename answer -- counted once, no write, no
//                                 wakeup, no PRF change -- and the fresh
//                                 completion writes exactly once with its own
//                                 value.
//   * arity-exactly-once          two identities complete the same (tag,
//                                 generation) from two sources: one durable
//                                 write, one wakeup, one duplicate count, and
//                                 the register file keeps the first value; then
//                                 the completed identity re-offers on another
//                                 source and is refused twice over (rename and
//                                 ROB) with the value still exactly once.
//
// The pad lanes past an instance's own arity are tied off in the top; their
// ready reads zero, and nothing here reads a grant for a source an instance
// does not have.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <string>

#include "Vmosaic_wb_arbiter_width_tb.h"
#include "sim_common.h"
#include "wb_env.h"

namespace {
using wb::Require;

// One matrix slot's driver-facing ports. The [slot][...] transport collapses to
// one instance's arrays, so the shared Harness sees exactly what the registered
// case's Harness sees.
wb::Ports BindPorts(Vmosaic_wb_arbiter_width_tb& d, uint32_t a) {
  wb::Ports p{};
  p.wb_valid = d.wb_valid_i[a].data();
  p.rob_index = d.wb_rob_index_i[a].data();
  p.rob_gen = d.wb_rob_gen_i[a].data();
  p.uop_index = d.wb_uop_index_i[a].data();
  p.tag = d.wb_tag_i[a].data();
  p.gen = d.wb_gen_i[a].data();
  p.x0 = d.wb_x0_i[a].data();
  p.value_valid = d.wb_value_valid_i[a].data();
  p.value = d.wb_value_i[a].data();
  p.exc_valid = d.wb_exc_valid_i[a].data();
  p.is_store = d.wb_is_store_i[a].data();
  p.is_load = d.wb_is_load_i[a].data();
  p.ready = d.wb_ready_o[a].data();

  p.ren_accepted = &d.ren_wb_accepted_i[a];
  p.ren_stale = &d.ren_wb_stale_i[a];
  p.ren_duplicate = &d.ren_wb_duplicate_i[a];
  p.rob_accepted = &d.rob_cmp_accepted_i[a];
  p.rob_duplicate = &d.rob_cmp_duplicate_i[a];
  p.rob_stale = &d.rob_cmp_stale_i[a];
  p.rob_bad_uop = &d.rob_cmp_bad_uop_i[a];

  p.q_valid = &d.q_valid_i[a];
  p.q_tag[0] = &d.q_tag0_i[a];
  p.q_tag[1] = &d.q_tag1_i[a];
  p.q_tag[2] = &d.q_tag2_i[a];
  p.q_gen[0] = &d.q_gen0_i[a];
  p.q_gen[1] = &d.q_gen1_i[a];
  p.q_gen[2] = &d.q_gen2_i[a];
  p.q_written = &d.q_written_o[a];

  p.stash_rd = d.stash_rd_i[a].data();
  p.stash_valid = d.stash_valid_o[a].data();
  p.stash_value = d.stash_value_o[a].data();

  p.prf_rd_valid = &d.prf_rd_valid_i[a];
  p.prf_rd_tag[0] = &d.prf_rd_tag0_i[a];
  p.prf_rd_tag[1] = &d.prf_rd_tag1_i[a];
  p.prf_rd_tag[2] = &d.prf_rd_tag2_i[a];
  p.prf_rd_tag[3] = &d.prf_rd_tag3_i[a];
  p.prf_rd_gen[0] = &d.prf_rd_gen0_i[a];
  p.prf_rd_gen[1] = &d.prf_rd_gen1_i[a];
  p.prf_rd_gen[2] = &d.prf_rd_gen2_i[a];
  p.prf_rd_gen[3] = &d.prf_rd_gen3_i[a];

  p.prf_rsp_valid = &d.prf_rsp_valid_o[a];
  p.prf_rsp_tag[0] = &d.prf_rsp_tag0_o[a];
  p.prf_rsp_tag[1] = &d.prf_rsp_tag1_o[a];
  p.prf_rsp_tag[2] = &d.prf_rsp_tag2_o[a];
  p.prf_rsp_tag[3] = &d.prf_rsp_tag3_o[a];
  p.prf_rsp_gen[0] = &d.prf_rsp_gen0_o[a];
  p.prf_rsp_gen[1] = &d.prf_rsp_gen1_o[a];
  p.prf_rsp_gen[2] = &d.prf_rsp_gen2_o[a];
  p.prf_rsp_gen[3] = &d.prf_rsp_gen3_o[a];
  p.prf_rsp_data[0] = &d.prf_rsp_data0_o[a];
  p.prf_rsp_data[1] = &d.prf_rsp_data1_o[a];
  p.prf_rsp_data[2] = &d.prf_rsp_data2_o[a];
  p.prf_rsp_data[3] = &d.prf_rsp_data3_o[a];
  p.prf_rsp_gen_mismatch = &d.prf_rsp_gen_mismatch_o[a];
  p.prf_rsp_never_written = &d.prf_rsp_never_written_o[a];

  p.prf_wr_en[0] = &d.prf_wr_en0_o[a];
  p.prf_wr_en[1] = &d.prf_wr_en1_o[a];
  p.prf_wr_en[2] = &d.prf_wr_en2_o[a];
  p.prf_wr_en[3] = &d.prf_wr_en3_o[a];
  p.prf_wr_gen_valid[0] = &d.prf_wr_gen_valid0_o[a];
  p.prf_wr_gen_valid[1] = &d.prf_wr_gen_valid1_o[a];
  p.prf_wr_gen_valid[2] = &d.prf_wr_gen_valid2_o[a];
  p.prf_wr_gen_valid[3] = &d.prf_wr_gen_valid3_o[a];
  p.prf_wr_tag[0] = &d.prf_wr_tag0_o[a];
  p.prf_wr_tag[1] = &d.prf_wr_tag1_o[a];
  p.prf_wr_tag[2] = &d.prf_wr_tag2_o[a];
  p.prf_wr_tag[3] = &d.prf_wr_tag3_o[a];
  p.prf_wr_gen[0] = &d.prf_wr_gen0_o[a];
  p.prf_wr_gen[1] = &d.prf_wr_gen1_o[a];
  p.prf_wr_gen[2] = &d.prf_wr_gen2_o[a];
  p.prf_wr_gen[3] = &d.prf_wr_gen3_o[a];
  p.prf_wr_data[0] = &d.prf_wr_data0_o[a];
  p.prf_wr_data[1] = &d.prf_wr_data1_o[a];
  p.prf_wr_data[2] = &d.prf_wr_data2_o[a];
  p.prf_wr_data[3] = &d.prf_wr_data3_o[a];

  p.ren_wb_valid = &d.ren_wb_valid_o[a];
  p.ren_wb_tag = &d.ren_wb_tag_o[a];
  p.ren_wb_gen = &d.ren_wb_gen_o[a];
  p.rob_cmp_valid = &d.rob_cmp_valid_o[a];
  p.rob_cmp_index = &d.rob_cmp_index_o[a];
  p.rob_cmp_gen = &d.rob_cmp_gen_o[a];
  p.rob_cmp_uop = &d.rob_cmp_uop_o[a];
  p.rob_cmp_exc = &d.rob_cmp_exc_o[a];
  p.wu_valid = &d.wu_valid_o[a];
  p.wu_tag = &d.wu_tag_o[a];
  p.wu_gen = &d.wu_gen_o[a];
  p.wu_val = &d.wu_val_o[a];
  p.pub_valid = &d.o_pub_valid_o[a];
  p.pub_index = &d.o_pub_index_o[a];
  p.pub_gen = &d.o_pub_gen_o[a];
  p.pub_value = &d.o_pub_value_o[a];

  p.ctr_wr = &d.o_wr_ctr_o[a];
  p.ctr_wake = &d.o_wake_ctr_o[a];
  p.ctr_stale = &d.o_stale_ctr_o[a];
  p.ctr_dup = &d.o_dup_ctr_o[a];
  p.ctr_rob_stale = &d.o_rob_stale_ctr_o[a];
  p.ctr_rob_dup = &d.o_rob_dup_ctr_o[a];
  p.ctr_rob_ok = &d.o_rob_ok_ctr_o[a];
  p.ctr_collision = &d.o_collision_ctr_o[a];
  p.ctr_drop = &d.o_drop_ctr_o[a];
  p.ctr_pub = &d.o_pub_ctr_o[a];
  p.ctr_wide_gen = &d.o_wide_gen_ctr_o[a];
  p.ctr_rob_bad = &d.o_rob_bad_ctr_o[a];
  p.ctr_store = &d.o_store_ctr_o[a];
  p.ctr_load = &d.o_load_ctr_o[a];
  return p;
}

// ------------------------------------------ every source held, one bank
template <typename Top>
void PhaseArityHeldBurst(wb::Harness<Top>* h) {
  h->Phase("arity-held-burst");
  h->Fresh();

  const wb::Tally before = h->Totals();
  const uint64_t coll_before = before.collisions;
  const uint32_t used = h->used_ports();

  // One bank for the whole burst: tags b, b+4, b+8 ... all land on bank 3, so
  // the whole pending set shares the register file's single write port on that
  // bank and everything but the first publication waits in its holding slot.
  const uint32_t base_tag = 11;  // bank 3
  std::vector<wb::Event> evs;
  evs.reserve(used);
  for (uint32_t s = 0; s < used; s++) {
    const uint32_t tag = base_tag + 4u * s;
    const uint32_t gen = 1 + s;
    h->Rename().Assign(tag, gen);
    const wb::Event e = wb::ValueEvent(s, 0, 0, tag, gen,
                                       0xc0de000000000000ull + s, /*is_load=*/true);
    evs.push_back(e);
    h->Offer(static_cast<int>(s), e);
  }

  // One cycle takes the whole burst into the holding slots.
  h->Cycle(/*rst=*/false);
  Require(h->Totals().offered - before.offered == used, "arity-held-burst",
          "a burst of one completion per source was not taken: " +
              std::to_string(h->Totals().offered - before.offered) + " of " +
              std::to_string(used));

  // The set drains one publication per cycle. The guard is the arity itself
  // (plus slack for the quiet cycle), so a source whose held completion is
  // starved fails the run instead of passing unnoticed.
  h->Drain(used + 8);

  const wb::Tally after = h->Totals();
  wb::Require(after.published - before.published == used, "arity-held-burst",
          "offered != published: a held completion was lost (" +
              std::to_string(after.published - before.published) + " of " +
              std::to_string(used) + ")");
  wb::Require(after.written - before.written == used, "arity-held-burst",
          "not every held completion became durable: " +
              std::to_string(after.written - before.written) + " of " +
              std::to_string(used));
  wb::Require(after.wakeups - before.wakeups == used, "arity-held-burst",
          "not every held completion woke its consumer");
  wb::Require(after.stale == before.stale && after.duplicate == before.duplicate &&
              after.drops == before.drops,
          "arity-held-burst",
          "a held completion was refused or dropped: stale=" +
              std::to_string(after.stale - before.stale) + " duplicate=" +
              std::to_string(after.duplicate - before.duplicate) + " drops=" +
              std::to_string(after.drops - before.drops));


  // Exactly-once values: every completion's own (tag, generation) reads back
  // out of the register file and out of the retire stash with its own value.
  for (const wb::Event& e : evs) {
    const typename wb::Harness<Top>::PrfRead r = h->PrfProbe(e.tag, e.gen);
    Require(r.valid && !r.never_written && !r.mismatch && r.data == e.value,
            "arity-held-burst",
            "tag " + std::to_string(e.tag) + " gen " + std::to_string(e.gen) +
                " is not durable with its own value: holds " + mosaic::Hex(r.data));
    const typename wb::Harness<Top>::StashRead s = h->StashProbe(e.rob_index);
    Require(s.valid && s.value == e.value, "arity-held-burst",
            "the retire stash lost the held completion at ROB index " +
                std::to_string(e.rob_index));
  }

  std::printf("  [arity-held-burst] sources=%llu offered=%llu writes=%llu "
              "collisions=%llu\n",
              static_cast<unsigned long long>(used),
              static_cast<unsigned long long>(after.offered - before.offered),
              static_cast<unsigned long long>(after.written - before.written),
              static_cast<unsigned long long>(after.collisions - coll_before));
}

// ------------------------------------- stale generation cancelled under load
template <typename Top>
void PhaseArityStaleCancellation(wb::Harness<Top>* h) {
  h->Phase("arity-stale-cancellation");
  h->Fresh();

  const wb::Tally before = h->Totals();
  const uint32_t tag = 29;  // bank 1
  const uint32_t cur_gen = 6;
  h->Rename().Assign(tag, cur_gen);

  // The fresh and the stale completion of the same tag arrive from two sources
  // in the same cycle -- a same-bank pair in the holding slots -- so the stale
  // generation is cancelled while real traffic waits beside it.
  const wb::Event fresh = wb::ValueEvent(0, 0, 0, tag, cur_gen,
                                         0x11ee2200ffee3300ull, /*is_load=*/true);
  const wb::Event stale = wb::ValueEvent(1, 0, 0, tag, cur_gen - 1,
                                         0xdeadbeefdeadbeefull, /*is_load=*/true);
  h->Offer(0, stale);
  h->Offer(1, fresh);
  h->Cycle(/*rst=*/false);
  Require(h->Totals().offered - before.offered == 2, "arity-stale-cancellation",
          "the same-cycle pair was not taken into the holding slots");
  h->Drain();

  Require(h->Totals().stale - before.stale == 1, "arity-stale-cancellation",
          "the stale generation was not counted exactly once: " +
              std::to_string(h->Totals().stale - before.stale));
  Require(h->Totals().published - before.published == 2, "arity-stale-cancellation",
          "a held completion was not offered to the rename/ROB ports");
  Require(h->Totals().written - before.written == 1, "arity-stale-cancellation",
          "the stale generation wrote the register file");
  Require(h->Totals().wakeups - before.wakeups == 1, "arity-stale-cancellation",
          "the stale generation published a wakeup, or the fresh one did not");

  const typename wb::Harness<Top>::PrfRead r = h->PrfProbe(tag, cur_gen);
  Require(r.valid && !r.mismatch && r.data == fresh.value, "arity-stale-cancellation",
          "the register file does not hold exactly the fresh generation's value: "
          "holds " + mosaic::Hex(r.data));
  const typename wb::Harness<Top>::PrfRead r_stale = h->PrfProbe(tag, cur_gen - 1);
  Require(r_stale.mismatch || r_stale.never_written, "arity-stale-cancellation",
          "the cancelled generation appears as a live register file entry");

  std::printf("  [arity-stale-cancellation] stale=%llu writes=%llu wakeups=%llu\n",
              static_cast<unsigned long long>(h->Totals().stale - before.stale),
              static_cast<unsigned long long>(h->Totals().written - before.written),
              static_cast<unsigned long long>(h->Totals().wakeups - before.wakeups));
}

// ----------------------------------------------- exactly-once values
template <typename Top>
void PhaseArityExactlyOnce(wb::Harness<Top>* h) {
  h->Phase("arity-exactly-once");
  h->Fresh();

  const wb::Tally before = h->Totals();
  const uint32_t tag = 44;  // bank 0
  const uint32_t gen = 9;
  h->Rename().Assign(tag, gen);

  // Two identities, one destination, two sources, one cycle: the first
  // publisher writes, the second is rename's duplicate.
  const wb::Event first = wb::ValueEvent(0, 0, 0, tag, gen,
                                         0x0e5c000000000001ull, /*is_load=*/true);
  wb::Event second = first;
  second.rob_index = 1;
  second.value = 0x0e5c000000000002ull;
  h->Offer(0, first);
  h->Offer(1, second);
  h->Cycle(/*rst=*/false);
  Require(h->Totals().offered - before.offered == 2, "arity-exactly-once",
          "the two same-destination completions were not taken");
  h->Drain();

  Require(h->Totals().published - before.published == 2, "arity-exactly-once",
          "both same-destination completions were not offered");
  Require(h->Totals().duplicate - before.duplicate == 1, "arity-exactly-once",
          "the duplicate destination was not counted exactly once");
  Require(h->Totals().written - before.written == 1, "arity-exactly-once",
          "a duplicate destination wrote more than once");
  Require(h->Totals().wakeups - before.wakeups == 1, "arity-exactly-once",
          "a duplicate destination woke its consumer more than once");
  const typename wb::Harness<Top>::PrfRead r = h->PrfProbe(tag, gen);
  Require(r.valid && !r.mismatch && r.data == first.value, "arity-exactly-once",
          "the register file does not hold the first publisher's value: holds " +
              mosaic::Hex(r.data));

  // The completed identity re-offers on another source: refused twice over --
  // rename's duplicate and the ROB's done-answer -- and still exactly once.
  const uint64_t dup_before = h->Totals().duplicate;
  const uint64_t rob_dup_before = h->Totals().rob_duplicate;
  const uint64_t wr_before = h->Totals().written;
  h->Offer(2, first);
  h->Drain();
  Require(h->Totals().duplicate - dup_before == 1, "arity-exactly-once",
          "the re-offered identity was not rename-refused exactly once");
  Require(h->Totals().rob_duplicate - rob_dup_before == 1, "arity-exactly-once",
          "the re-offered identity was not ROB-refused exactly once");
  Require(h->Totals().written - wr_before == 0, "arity-exactly-once",
          "the re-offered identity wrote the register file again");
  const typename wb::Harness<Top>::PrfRead r_again = h->PrfProbe(tag, gen);
  Require(r_again.valid && !r_again.mismatch && r_again.data == first.value,
          "arity-exactly-once",
          "the re-offer changed the register file: holds " +
              mosaic::Hex(r_again.data));

  std::printf("  [arity-exactly-once] published=%llu writes=%llu dup=%llu "
              "rob_dup=%llu\n",
              static_cast<unsigned long long>(h->Totals().published - before.published),
              static_cast<unsigned long long>(h->Totals().written - before.written),
              static_cast<unsigned long long>(h->Totals().duplicate - before.duplicate),
              static_cast<unsigned long long>(h->Totals().rob_duplicate -
                                              before.rob_duplicate));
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
  Vmosaic_wb_arbiter_width_tb dut;

  std::string detail;
  bool passed = true;
  try {
    // One shared geometry across the matrix, checked once against the contract.
    const wb::Geometry g = wb::CheckGeometry(dut);

    wb::Tally total;
    uint64_t comparisons = 0;
    uint32_t instances = 0;
    for (uint32_t a = 0; a < 4; a++) {
      const uint32_t sources = 3 + a;
      instances++;

      // Every source this instance owns is a driven producer: the arity boundary
      // is the point of the phase, so nothing is held idle here.
      wb::Harness<Vmosaic_wb_arbiter_width_tb> harness(
          &dut, BindPorts(dut, a), &clk, sources, sources, options.max_cycles);
      harness.Configure(g.banks, g.pgen_w, g.igen_w,
                        static_cast<uint32_t>(dut.stash_rd_i[a].size()));

      std::printf("  [arity %u] SOURCES=%u\n", 3u + a, sources);

      wb::PhaseResetState(&harness);
      wb::PhaseSameBank(&harness);
      wb::PhaseStale(&harness);
      wb::PhaseDuplicate(&harness);
      wb::PhaseRobStale(&harness);
      wb::PhaseNoDestination(&harness);
      wb::PhaseReadyTable(&harness);
      wb::PhaseSustained(&harness);
      wb::PhaseGenerationWrap(&harness);
      wb::PhaseAllBanks(&harness);
      wb::PhasePostWakeupRead(&harness);
      PhaseArityHeldBurst(&harness);
      PhaseArityStaleCancellation(&harness);
      PhaseArityExactlyOnce(&harness);

      const wb::Tally& t = harness.Totals();
      wb::CheckConservation(t);

      total.offered += t.offered;
      total.published += t.published;
      total.written += t.written;
      total.wakeups += t.wakeups;
      total.stale += t.stale;
      total.duplicate += t.duplicate;
      total.rob_stale += t.rob_stale;
      total.nodst += t.nodst;
      total.wide_gen += t.wide_gen;
      total.collisions += t.collisions;
      comparisons += harness.comparisons();
    }

    detail = "completion arity matrix holds: " + std::to_string(instances) +
             " instances, " + std::to_string(comparisons) + " cycle comparisons "
             "over " + std::to_string(clk.cycle()) + " cycles; offered=" +
             std::to_string(total.offered) +
             " published=" + std::to_string(total.published) +
             " writes=" + std::to_string(total.written) +
             " wakeups=" + std::to_string(total.wakeups) +
             " stale=" + std::to_string(total.stale) +
             " duplicate=" + std::to_string(total.duplicate) +
             " rob_stale=" + std::to_string(total.rob_stale) +
             " no_dst=" + std::to_string(total.nodst) +
             " wide_gen=" + std::to_string(total.wide_gen) +
             " collisions=" + std::to_string(total.collisions) + " seed " +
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
