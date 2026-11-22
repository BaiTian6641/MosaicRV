// ============================================================================
// tb_tile_rc.cpp — EF-04: Per-Site Write-Through Tile Register-Value Locality
// Cache Unit Testbench
//
// Exercises `mosaic_tile_rc`:
//   - Keyed lookup `{hart_id, prf_tag, prf_gen, owner_gen}`: exact hit vs
//     mismatch on any field (including `prf_gen` & `owner_gen`)
//   - Fill installs with `durable_prf_acked == 0`; `prf_wb_ack_valid_i` promotes
//     `durable_prf_acked <= 1`
//   - Refusal to evict `!durable_prf_acked` or `consumer_holds != 0` entries
//     (`o_evict_refused_o` pulse, `fill_fallback_prf_o`, zero data loss)
//   - Consumer hold acquire/release, saturation at 15 (no wrap), same-cycle acq+rel
//   - Selective `kill_valid_i` (`kill_gen_i`), `recycle_valid_i`, `flush_i`,
//     `owner_change_i` (with same-cycle lookup refusal)
//   - `o_drain_ready_o` invariant (1 iff zero undurable entries and zero holds)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_tile_rc.h"

namespace {

void Step(Vmosaic_tile_rc* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_tile_rc* dut) {
  dut->flush_i = 0;
  dut->owner_change_i = 0;
  dut->kill_valid_i = 0;
  dut->kill_hart_i = 0;
  dut->kill_gen_i = 0;
  dut->recycle_valid_i = 0;
  dut->recycle_hart_i = 0;
  dut->recycle_tag_i = 0;
  dut->fill_valid_i = 0;
  dut->fill_hart_i = 0;
  dut->fill_prf_tag_i = 0;
  dut->fill_prf_gen_i = 0;
  dut->fill_owner_gen_i = 0;
  dut->fill_data_i = 0;
  dut->prf_wb_ack_valid_i = 0;
  dut->prf_wb_ack_hart_i = 0;
  dut->prf_wb_ack_tag_i = 0;
  dut->prf_wb_ack_gen_i = 0;
  dut->rd_valid_i = 0;
  dut->rd_hart_i = 0;
  dut->rd_prf_tag_i = 0;
  dut->rd_prf_gen_i = 0;
  dut->rd_owner_gen_i = 0;
  dut->hold_acq_i = 0;
  dut->hold_acq_hart_i = 0;
  dut->hold_acq_tag_i = 0;
  dut->hold_acq_gen_i = 0;
  dut->hold_acq_owner_gen_i = 0;
  dut->hold_rel_i = 0;
  dut->hold_rel_hart_i = 0;
  dut->hold_rel_tag_i = 0;
  dut->hold_rel_gen_i = 0;
  dut->hold_rel_owner_gen_i = 0;
  dut->dbg_index_i = 0;
}

void Reset(Vmosaic_tile_rc* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  ClearInputs(dut);
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n = 1;
  Step(dut, clk);
}

void ExpectCheck(mosaic::Reporter* rep, bool cond, const std::string& where,
                 const std::string& exp, const std::string& act) {
  if (!cond) {
    rep->Mismatch(where, exp, act);
  }
  rep->Check(cond, where + ": " + exp);
}

void DoFill(Vmosaic_tile_rc* dut, mosaic::ClockDriver* clk, uint8_t hart,
            uint8_t tag, uint8_t pgen, uint8_t ogen, uint64_t val) {
  dut->fill_valid_i = 1;
  dut->fill_hart_i = hart;
  dut->fill_prf_tag_i = tag;
  dut->fill_prf_gen_i = pgen;
  dut->fill_owner_gen_i = ogen;
  dut->fill_data_i = val;
  Step(dut, clk);
  dut->fill_valid_i = 0;
}

void DoAck(Vmosaic_tile_rc* dut, mosaic::ClockDriver* clk, uint8_t hart,
           uint8_t tag, uint8_t pgen) {
  dut->prf_wb_ack_valid_i = 1;
  dut->prf_wb_ack_hart_i = hart;
  dut->prf_wb_ack_tag_i = tag;
  dut->prf_wb_ack_gen_i = pgen;
  Step(dut, clk);
  dut->prf_wb_ack_valid_i = 0;
}

void ProbeRead(Vmosaic_tile_rc* dut, uint8_t hart, uint8_t tag, uint8_t pgen,
               uint8_t ogen) {
  dut->rd_valid_i = 1;
  dut->rd_hart_i = hart;
  dut->rd_prf_tag_i = tag;
  dut->rd_prf_gen_i = pgen;
  dut->rd_owner_gen_i = ogen;
  dut->eval();
}

void RunSuite(Vmosaic_tile_rc* dut, mosaic::ClockDriver* clk,
              mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Reset state
  ExpectCheck(rep,
              dut->o_drain_ready_o == 1 && dut->o_valid_count_o == 0 &&
                  dut->o_evict_refused_o == 0,
              "reset", "drain_ready=1, count=0, evict_refused=0",
              "drain=" + std::to_string(dut->o_drain_ready_o) +
                  " count=" + std::to_string(dut->o_valid_count_o));

  // 2. Fill installs undurable entry; full-key lookup hits, mismatched fields miss
  const uint64_t val0 = 0xCAFEBABE12345678ULL;
  DoFill(dut, clk, 0, 3, 10, 1, val0);
  ExpectCheck(rep, dut->o_valid_count_o == 1 && dut->o_drain_ready_o == 0,
              "fill_undurable", "count=1, drain_ready=0 while undurable",
              "drain=" + std::to_string(dut->o_drain_ready_o));

  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep,
              dut->rd_hit_o == 1 && dut->rd_miss_o == 0 &&
                  dut->rd_data_o == val0 && dut->rd_durable_o == 0,
              "lookup_exact_hit", "hit=1, data matches, durable=0",
              "hit=" + std::to_string(dut->rd_hit_o) +
                  " data=" + mosaic::Hex(dut->rd_data_o));

  // Mismatch hart_id
  ProbeRead(dut, 1, 3, 10, 1);
  ExpectCheck(rep, dut->rd_hit_o == 0 && dut->rd_miss_o == 1,
              "lookup_mismatch_hart", "miss on wrong hart_id",
              "hit=" + std::to_string(dut->rd_hit_o));

  // Mismatch prf_tag
  ProbeRead(dut, 0, 4, 10, 1);
  ExpectCheck(rep, dut->rd_hit_o == 0 && dut->rd_miss_o == 1,
              "lookup_mismatch_tag", "miss on wrong prf_tag",
              "hit=" + std::to_string(dut->rd_hit_o));

  // Mismatch prf_gen (MUST fail under MOSAIC_RC_MUTANT_IGNORE_GEN)
  ProbeRead(dut, 0, 3, 11, 1);
  ExpectCheck(rep, dut->rd_hit_o == 0 && dut->rd_miss_o == 1,
              "lookup_mismatch_prf_gen", "miss on wrong prf_gen",
              "hit=" + std::to_string(dut->rd_hit_o));

  // Mismatch owner_gen (MUST fail under MOSAIC_RC_MUTANT_IGNORE_GEN)
  ProbeRead(dut, 0, 3, 10, 2);
  ExpectCheck(rep, dut->rd_hit_o == 0 && dut->rd_miss_o == 1,
              "lookup_mismatch_owner_gen", "miss on wrong owner_gen",
              "hit=" + std::to_string(dut->rd_hit_o));
  dut->rd_valid_i = 0;

  // 3. PRF WB ack with wrong gen leaves undurable; matching gen sets durable=1
  DoAck(dut, clk, 0, 3, 11);
  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep, dut->rd_durable_o == 0 && dut->o_drain_ready_o == 0,
              "ack_mismatch_ignored", "wrong gen ack leaves entry undurable",
              "durable=" + std::to_string(dut->rd_durable_o));
  dut->rd_valid_i = 0;

  DoAck(dut, clk, 0, 3, 10);
  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep, dut->rd_durable_o == 1 && dut->o_drain_ready_o == 1,
              "ack_match_durable", "matching ack sets durable=1 and drain_ready=1",
              "durable=" + std::to_string(dut->rd_durable_o) +
                  " drain=" + std::to_string(dut->o_drain_ready_o));
  dut->rd_valid_i = 0;

  // 4. Consumer holds acquire/release, saturation at 15, same-cycle acq+rel
  for (int h = 0; h < 15; ++h) {
    dut->hold_acq_i = 1;
    dut->hold_acq_hart_i = 0;
    dut->hold_acq_tag_i = 3;
    dut->hold_acq_gen_i = 10;
    dut->hold_acq_owner_gen_i = 1;
    dut->eval();
    ExpectCheck(rep, dut->hold_acq_ok_o == 1 && dut->hold_acq_full_o == 0,
                "hold_acq_step", "hold_acq_ok_o=1 while holds < 15",
                "ok=" + std::to_string(dut->hold_acq_ok_o));
    Step(dut, clk);
  }
  dut->hold_acq_i = 0;

  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep, dut->rd_holds_o == 15 && dut->o_drain_ready_o == 0,
              "hold_count_15", "holds=15 and drain_ready=0",
              "holds=" + std::to_string(dut->rd_holds_o));
  dut->rd_valid_i = 0;

  // 16th hold acquire must be refused cleanly without wraparound to 0!
  dut->hold_acq_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->hold_acq_ok_o == 0 && dut->hold_acq_full_o == 1,
              "hold_acq_full_refused", "16th hold refused cleanly",
              "ok=" + std::to_string(dut->hold_acq_ok_o) +
                  " full=" + std::to_string(dut->hold_acq_full_o));
  Step(dut, clk);
  dut->hold_acq_i = 0;

  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep, dut->rd_holds_o == 15, "hold_no_wrap",
              "holds stays 15 after refused 16th acquire",
              "holds=" + std::to_string(dut->rd_holds_o));
  dut->rd_valid_i = 0;

  // Simultaneous acquire + release keeps holds at 15
  dut->hold_acq_i = 1;
  dut->hold_rel_i = 1;
  dut->hold_rel_hart_i = 0;
  dut->hold_rel_tag_i = 3;
  dut->hold_rel_gen_i = 10;
  dut->hold_rel_owner_gen_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->hold_acq_ok_o == 1, "hold_simul_acq_rel_ok",
              "simultaneous acq+rel allowed at 15",
              "ok=" + std::to_string(dut->hold_acq_ok_o));
  Step(dut, clk);
  dut->hold_acq_i = 0;
  dut->hold_rel_i = 0;

  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep, dut->rd_holds_o == 15, "hold_simul_preserved",
              "holds remains 15",
              "holds=" + std::to_string(dut->rd_holds_o));
  dut->rd_valid_i = 0;

  // Release all 15 holds
  for (int h = 0; h < 15; ++h) {
    dut->hold_rel_i = 1;
    Step(dut, clk);
  }
  dut->hold_rel_i = 0;
  ProbeRead(dut, 0, 3, 10, 1);
  ExpectCheck(rep, dut->rd_holds_o == 0 && dut->o_drain_ready_o == 1,
              "hold_all_released", "holds=0 and drain_ready=1",
              "holds=" + std::to_string(dut->rd_holds_o) +
                  " drain=" + std::to_string(dut->o_drain_ready_o));
  dut->rd_valid_i = 0;

  // 5. Undurable eviction refusal across all 16 slots
  //    (MUST catch MOSAIC_RC_MUTANT_DROP_UNDURABLE!)
  dut->flush_i = 1;
  Step(dut, clk);
  dut->flush_i = 0;

  for (uint8_t i = 0; i < 16; ++i) {
    DoFill(dut, clk, 0, i, 1, 1, 0x10000000ULL + i);
  }
  ExpectCheck(rep, dut->o_valid_count_o == 16 && dut->o_drain_ready_o == 0,
              "full_16_undurable", "16 undurable entries resident",
              "count=" + std::to_string(dut->o_valid_count_o));

  // 17th fill must be REFUSED and fall back cleanly to durable PRF
  dut->fill_valid_i = 1;
  dut->fill_hart_i = 0;
  dut->fill_prf_tag_i = 16;
  dut->fill_prf_gen_i = 1;
  dut->fill_owner_gen_i = 1;
  dut->fill_data_i = 0xDEADBEEFDEADBEEFULL;
  dut->eval();
  ExpectCheck(rep, dut->fill_ok_o == 0 && dut->fill_fallback_prf_o == 1,
              "undurable_evict_refused_comb",
              "fill_ok_o=0, fill_fallback_prf_o=1 when all 16 entries undurable",
              "fill_ok=" + std::to_string(dut->fill_ok_o) +
                  " fb=" + std::to_string(dut->fill_fallback_prf_o));
  Step(dut, clk);
  dut->fill_valid_i = 0;

  ExpectCheck(rep,
              dut->o_evict_refused_o == 1 && dut->o_evict_refused_ctr_o == 1,
              "undurable_evict_refused_pulse",
              "o_evict_refused_o=1 pulse and counter incremented",
              "refused=" + std::to_string(dut->o_evict_refused_o) +
                  " ctr=" + std::to_string(dut->o_evict_refused_ctr_o));

  // Verify ALL 16 undurable entries survived intact and tag 16 is absent!
  for (uint8_t i = 0; i < 16; ++i) {
    ProbeRead(dut, 0, i, 1, 1);
    ExpectCheck(rep, dut->rd_hit_o == 1 && dut->rd_data_o == (0x10000000ULL + i),
                "undurable_entry_intact_" + std::to_string(i),
                "original undurable entry preserved",
                "hit=" + std::to_string(dut->rd_hit_o) +
                    " data=" + mosaic::Hex(dut->rd_data_o));
  }
  ProbeRead(dut, 0, 16, 1, 1);
  ExpectCheck(rep, dut->rd_hit_o == 0 && dut->rd_miss_o == 1,
              "refused_fill_not_installed", "tag 16 dropped to PRF fallback",
              "hit=" + std::to_string(dut->rd_hit_o));
  dut->rd_valid_i = 0;

  // 6. Consumer-held eviction refusal even when durable == 1
  for (uint8_t i = 0; i < 16; ++i) {
    DoAck(dut, clk, 0, i, 1);
    dut->hold_acq_i = 1;
    dut->hold_acq_hart_i = 0;
    dut->hold_acq_tag_i = i;
    dut->hold_acq_gen_i = 1;
    dut->hold_acq_owner_gen_i = 1;
    Step(dut, clk);
    dut->hold_acq_i = 0;
  }

  dut->fill_valid_i = 1;
  dut->fill_hart_i = 0;
  dut->fill_prf_tag_i = 17;
  dut->fill_prf_gen_i = 1;
  dut->fill_owner_gen_i = 1;
  dut->fill_data_i = 0x5555555555555555ULL;
  dut->eval();
  ExpectCheck(rep, dut->fill_ok_o == 0 && dut->fill_fallback_prf_o == 1,
              "held_evict_refused", "held durable entries cannot be evicted",
              "fill_ok=" + std::to_string(dut->fill_ok_o));
  Step(dut, clk);
  dut->fill_valid_i = 0;
  ExpectCheck(rep, dut->o_evict_refused_o == 1, "held_evict_refused_pulse",
              "o_evict_refused_o=1 when all durable entries held",
              "refused=" + std::to_string(dut->o_evict_refused_o));

  // Release hold on tag 5 ONLY -> now tag 5 is durable + unheld, so tag 17 evicts tag 5!
  dut->hold_rel_i = 1;
  dut->hold_rel_hart_i = 0;
  dut->hold_rel_tag_i = 5;
  dut->hold_rel_gen_i = 1;
  dut->hold_rel_owner_gen_i = 1;
  Step(dut, clk);
  dut->hold_rel_i = 0;

  dut->fill_valid_i = 1;
  dut->fill_prf_tag_i = 17;
  dut->fill_data_i = 0x7777777777777777ULL;
  dut->eval();
  ExpectCheck(rep, dut->fill_ok_o == 1, "unheld_durable_victim_accepted",
              "fill accepted when one durable unheld entry exists",
              "fill_ok=" + std::to_string(dut->fill_ok_o));
  Step(dut, clk);
  dut->fill_valid_i = 0;
  ExpectCheck(rep, dut->o_evict_valid_o == 1, "evict_pulse_set",
              "o_evict_valid_o=1 on replacement",
              "evict=" + std::to_string(dut->o_evict_valid_o));

  ProbeRead(dut, 0, 5, 1, 1);
  ExpectCheck(rep, dut->rd_miss_o == 1, "victim_tag5_evicted",
              "unheld tag 5 evicted", "hit=" + std::to_string(dut->rd_hit_o));
  ProbeRead(dut, 0, 17, 1, 1);
  ExpectCheck(rep, dut->rd_hit_o == 1 && dut->rd_data_o == 0x7777777777777777ULL,
              "new_tag17_resident", "tag 17 installed cleanly",
              "hit=" + std::to_string(dut->rd_hit_o));
  dut->rd_valid_i = 0;

  // 7. Kill (with same-cycle lookup refusal), recycle, owner_change
  dut->flush_i = 1;
  Step(dut, clk);
  dut->flush_i = 0;

  DoFill(dut, clk, 0, 1, 20, 1, 0xAAAAULL);
  DoFill(dut, clk, 0, 2, 21, 1, 0xBBBBULL);
  DoFill(dut, clk, 0, 3, 22, 1, 0xCCCCULL);

  // Same-cycle kill_gen_i = 20 must refuse lookup on cycle of kill
  dut->kill_valid_i = 1;
  dut->kill_hart_i = 0;
  dut->kill_gen_i = 20;
  ProbeRead(dut, 0, 1, 20, 1);
  ExpectCheck(rep, dut->rd_hit_o == 0 && dut->rd_miss_o == 1,
              "kill_same_cycle_refuse",
              "lookup refuses hit in same cycle as kill_valid_i",
              "hit=" + std::to_string(dut->rd_hit_o));
  Step(dut, clk);
  dut->kill_valid_i = 0;
  dut->rd_valid_i = 0;

  // Entry with gen 21 must survive kill_gen 20
  ProbeRead(dut, 0, 2, 21, 1);
  ExpectCheck(rep, dut->rd_hit_o == 1 && dut->rd_data_o == 0xBBBBULL,
              "kill_preserves_other_gen", "gen 21 survives kill of gen 20",
              "hit=" + std::to_string(dut->rd_hit_o));
  dut->rd_valid_i = 0;

  // Recycle tag 2
  dut->recycle_valid_i = 1;
  dut->recycle_hart_i = 0;
  dut->recycle_tag_i = 2;
  Step(dut, clk);
  dut->recycle_valid_i = 0;
  ProbeRead(dut, 0, 2, 21, 1);
  ExpectCheck(rep, dut->rd_miss_o == 1, "recycle_invalidates_tag",
              "tag 2 invalidated on recycle",
              "hit=" + std::to_string(dut->rd_hit_o));
  dut->rd_valid_i = 0;

  // Owner change clears remaining entries and sets drain_ready=1
  dut->owner_change_i = 1;
  Step(dut, clk);
  dut->owner_change_i = 0;
  ExpectCheck(rep, dut->o_valid_count_o == 0 && dut->o_drain_ready_o == 1,
              "owner_change_clears_all", "count=0, drain_ready=1 after owner_change_i",
              "count=" + std::to_string(dut->o_valid_count_o));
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
  Vmosaic_tile_rc dut;

  RunSuite(&dut, &clk, &reporter);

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
