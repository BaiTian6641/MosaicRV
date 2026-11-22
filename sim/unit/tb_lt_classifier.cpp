// ============================================================================
// tb_lt_classifier.cpp — EF-02 + EF-03: L-path / T-path Classifier &
// Data-Centric Placement Unit Testbench
//
// Exercises `mosaic_lt_classifier`:
//   - Hard unbypassable filter (`capability_mask_i & owner_mask_i & credit_avail_mask_i`)
//   - Producer provenance table `{valid, prf_gen, prod_cluster, durable}`:
//     writeback install, generation match/mismatch, `reuse_i` & `flush_i`
//   - Bounded 2-bit saturating criticality predictor (0..3) & `ctx_change_i`
//   - Soft memory-preview target-tile hint (valid only when valid && ttl != 0)
//   - Occupancy-aware deterministic scoring & lowest-index tie-break
//   - Mandatory fairness (`age_escape` at `uop_age_i >= AGE_ESCAPE_MAX` and
//     `T_MIN_RESERVE` against a flood of `critical=3` ops)
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_lt_classifier.h"

namespace {

void Step(Vmosaic_lt_classifier* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_lt_classifier* dut) {
  dut->flush_i = 0;
  dut->ctx_change_i = 0;
  dut->req_valid_i = 0;
  dut->req_pc_i = 0x80001000ULL;
  dut->req_is_vec_i = 0;
  dut->req_is_long_lat_i = 0;
  dut->req_is_mem_i = 0;
  dut->req_rs1_valid_i = 0;
  dut->req_rs1_tag_i = 0;
  dut->req_rs1_gen_i = 0;
  dut->req_rs2_valid_i = 0;
  dut->req_rs2_tag_i = 0;
  dut->req_rs2_gen_i = 0;
  dut->uop_age_i = 0;
  dut->capability_mask_i = 0xF;
  dut->owner_mask_i = 0xF;
  dut->credit_avail_mask_i = 0xF;
  dut->cluster_is_t_mask_i = 0xC;  // clusters 0,1 = L_PATH; clusters 2,3 = T_PATH
  dut->cluster_occ_i = 0;
  dut->mem_hint_valid_i = 0;
  dut->mem_hint_cluster_i = 0;
  dut->mem_hint_ttl_i = 0;
  dut->wb_valid_i = 0;
  dut->wb_tag_i = 0;
  dut->wb_gen_i = 0;
  dut->wb_cluster_i = 0;
  dut->wb_durable_i = 0;
  dut->reuse_i = 0;
  dut->reuse_tag_i = 0;
  dut->train_valid_i = 0;
  dut->train_pc_i = 0;
  dut->train_stalled_i = 0;
}

uint16_t PackOcc(uint8_t c0, uint8_t c1, uint8_t c2, uint8_t c3) {
  return static_cast<uint16_t>((c0 & 0xF) | ((c1 & 0xF) << 4) |
                               ((c2 & 0xF) << 8) | ((c3 & 0xF) << 12));
}

void Reset(Vmosaic_lt_classifier* dut, mosaic::ClockDriver* clk) {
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

void TrainCriticality(Vmosaic_lt_classifier* dut, mosaic::ClockDriver* clk,
                      uint64_t pc, uint8_t stalled, int count) {
  for (int i = 0; i < count; ++i) {
    dut->train_valid_i = 1;
    dut->train_pc_i = pc;
    dut->train_stalled_i = stalled;
    Step(dut, clk);
  }
  dut->train_valid_i = 0;
}

void RunSuite(Vmosaic_lt_classifier* dut, mosaic::ClockDriver* clk,
              mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Reset telemetry checks
  ExpectCheck(rep,
              dut->o_l_grant_ctr_o == 0 && dut->o_t_grant_ctr_o == 0 &&
                  dut->o_illegal_ctr_o == 0 && dut->o_escape_ctr_o == 0 &&
                  dut->o_prov_stale_rej_ctr_o == 0,
              "reset", "all telemetry counters zero",
              "non-zero counter after reset");

  // 2. Hard unbypassable filter (capability & owner & credit)
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->capability_mask_i = 0x0;
  dut->owner_mask_i = 0xF;
  dut->credit_avail_mask_i = 0xF;
  dut->eval();
  ExpectCheck(rep, dut->legal_o == 0 && dut->elig_mask_o == 0,
              "hard_filter_cap_zero", "legal_o=0 when capability_mask=0",
              "legal_o=" + std::to_string(dut->legal_o));
  Step(dut, clk);
  ExpectCheck(rep, dut->o_illegal_ctr_o == 1 && dut->o_l_grant_ctr_o == 0 &&
                       dut->o_t_grant_ctr_o == 0,
              "hard_filter_illegal_ctr", "o_illegal_ctr_o=1 and zero grants",
              "illegal=" + std::to_string(dut->o_illegal_ctr_o));

  // Partial capability: only L-clusters 0,1 capable, even if vector + mem hint to 3
  dut->capability_mask_i = 0x3;
  dut->req_is_vec_i = 1;
  dut->req_is_mem_i = 1;
  dut->mem_hint_valid_i = 1;
  dut->mem_hint_cluster_i = 3;
  dut->mem_hint_ttl_i = 4;
  dut->eval();
  ExpectCheck(rep, dut->legal_o == 1 && dut->dst_cluster_o <= 1,
              "hard_filter_cap_subset", "dst_cluster_o in capable subset {0,1}",
              "dst_cluster_o=" + std::to_string(dut->dst_cluster_o));

  // Owner mask zero & credit zero must also yield legal_o == 0
  dut->capability_mask_i = 0xF;
  dut->owner_mask_i = 0x0;
  dut->eval();
  ExpectCheck(rep, dut->legal_o == 0, "hard_filter_owner_zero",
              "legal_o=0 when owner_mask=0",
              "legal_o=" + std::to_string(dut->legal_o));
  dut->owner_mask_i = 0xF;
  dut->credit_avail_mask_i = 0x0;
  dut->eval();
  ExpectCheck(rep, dut->legal_o == 0, "hard_filter_credit_zero",
              "legal_o=0 when credit_avail_mask=0",
              "legal_o=" + std::to_string(dut->legal_o));

  // 3. Criticality predictor training (0..3 saturation & ctx_change_i)
  ClearInputs(dut);
  const uint64_t pc_crit = 0x80002040ULL;
  const uint64_t pc_bg = 0x80002080ULL;
  TrainCriticality(dut, clk, pc_crit, 1, 5);  // saturate to 3
  dut->req_pc_i = pc_crit;
  dut->eval();
  ExpectCheck(rep, dut->criticality_o == 3, "crit_sat_high", "criticality_o=3",
              "criticality_o=" + std::to_string(dut->criticality_o));

  TrainCriticality(dut, clk, pc_crit, 0, 2);  // 3 -> 2 -> 1
  dut->eval();
  ExpectCheck(rep, dut->criticality_o == 1, "crit_dec", "criticality_o=1",
              "criticality_o=" + std::to_string(dut->criticality_o));

  TrainCriticality(dut, clk, pc_crit, 0, 4);  // saturate at 0
  dut->eval();
  ExpectCheck(rep, dut->criticality_o == 0, "crit_sat_low", "criticality_o=0",
              "criticality_o=" + std::to_string(dut->criticality_o));

  // Train pc_crit back to 3, then test ctx_change_i reset
  TrainCriticality(dut, clk, pc_crit, 1, 3);
  dut->eval();
  ExpectCheck(rep, dut->criticality_o == 3, "crit_retrain_3", "criticality_o=3",
              "criticality_o=" + std::to_string(dut->criticality_o));
  dut->ctx_change_i = 1;
  Step(dut, clk);
  dut->ctx_change_i = 0;
  dut->eval();
  ExpectCheck(rep, dut->criticality_o == 0, "crit_ctx_reset",
              "criticality_o=0 after ctx_change_i",
              "criticality_o=" + std::to_string(dut->criticality_o));

  // Train pc_crit back to 3 for remaining tests; pc_bg stays 0
  TrainCriticality(dut, clk, pc_crit, 1, 3);
  dut->req_pc_i = pc_bg;
  dut->eval();
  ExpectCheck(rep, dut->criticality_o == 0, "crit_other_pc_bg",
              "pc_bg stays 0",
              "criticality_o=" + std::to_string(dut->criticality_o));

  // 4. Producer provenance table + generation check + reuse/flush
  ClearInputs(dut);
  dut->wb_valid_i = 1;
  dut->wb_tag_i = 5;
  dut->wb_gen_i = 1;
  dut->wb_cluster_i = 1;
  dut->wb_durable_i = 1;
  Step(dut, clk);
  dut->wb_valid_i = 0;

  // Matching {tag=5, gen=1} with critical=3 PC steers to L_PATH cluster 1
  dut->req_valid_i = 1;
  dut->req_pc_i = pc_crit;
  dut->req_rs1_valid_i = 1;
  dut->req_rs1_tag_i = 5;
  dut->req_rs1_gen_i = 1;
  dut->cluster_occ_i = PackOcc(0, 2, 0, 0);  // cluster 1 slightly loaded, still wins via +20 prov
  dut->eval();
  ExpectCheck(rep,
              dut->rs1_prov_hit_o == 1 && dut->path_class_o == 0 &&
                  dut->dst_cluster_o == 1,
              "prov_hit_match", "rs1_prov_hit=1, L_PATH (0), cluster 1",
              "hit=" + std::to_string(dut->rs1_prov_hit_o) +
                  " path=" + std::to_string(dut->path_class_o) +
                  " clus=" + std::to_string(dut->dst_cluster_o));

  // Stale generation {tag=5, gen=2} MUST miss provenance and NOT steer to loaded cluster 1!
  dut->req_rs1_gen_i = 2;
  dut->eval();
  ExpectCheck(rep, dut->rs1_prov_hit_o == 0 && dut->dst_cluster_o == 0,
              "prov_stale_gen_reject",
              "rs1_prov_hit=0 and fallback to unloaded cluster 0",
              "hit=" + std::to_string(dut->rs1_prov_hit_o) +
                  " clus=" + std::to_string(dut->dst_cluster_o));
  Step(dut, clk);
  ExpectCheck(rep, dut->o_prov_stale_rej_ctr_o >= 1, "prov_stale_ctr",
              "o_prov_stale_rej_ctr_o >= 1",
              "ctr=" + std::to_string(dut->o_prov_stale_rej_ctr_o));

  // Two-source conflict: speculative cluster 0 (+14) vs durable cluster 1 (+20)
  ClearInputs(dut);
  dut->wb_valid_i = 1;
  dut->wb_tag_i = 6;
  dut->wb_gen_i = 3;
  dut->wb_cluster_i = 0;
  dut->wb_durable_i = 0;  // speculative
  Step(dut, clk);
  dut->wb_tag_i = 7;
  dut->wb_gen_i = 3;
  dut->wb_cluster_i = 1;
  dut->wb_durable_i = 1;  // durable
  Step(dut, clk);
  dut->wb_valid_i = 0;

  dut->req_valid_i = 1;
  dut->req_pc_i = pc_crit;
  dut->req_rs1_valid_i = 1;
  dut->req_rs1_tag_i = 6;
  dut->req_rs1_gen_i = 3;
  dut->req_rs2_valid_i = 1;
  dut->req_rs2_tag_i = 7;
  dut->req_rs2_gen_i = 3;
  dut->eval();
  ExpectCheck(rep,
              dut->rs1_prov_hit_o == 1 && dut->rs2_prov_hit_o == 1 &&
                  dut->dst_cluster_o == 1,
              "prov_two_source_durable_wins",
              "both hit and durable cluster 1 wins over speculative cluster 0",
              "clus=" + std::to_string(dut->dst_cluster_o));

  // reuse_i invalidates tag 7
  dut->req_valid_i = 0;
  dut->reuse_i = 1;
  dut->reuse_tag_i = 7;
  Step(dut, clk);
  dut->reuse_i = 0;
  dut->req_valid_i = 1;
  dut->eval();
  ExpectCheck(rep,
              dut->rs1_prov_hit_o == 1 && dut->rs2_prov_hit_o == 0 &&
                  dut->dst_cluster_o == 0,
              "prov_reuse_inval",
              "tag 7 invalidated by reuse_i; tag 6 steers to cluster 0",
              "rs2_hit=" + std::to_string(dut->rs2_prov_hit_o) +
                  " clus=" + std::to_string(dut->dst_cluster_o));

  // flush_i invalidates remaining provenance entries
  dut->req_valid_i = 0;
  dut->flush_i = 1;
  Step(dut, clk);
  dut->flush_i = 0;
  dut->req_valid_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->rs1_prov_hit_o == 0 && dut->rs2_prov_hit_o == 0,
              "prov_flush_inval", "all provenance cleared on flush_i",
              "rs1_hit=" + std::to_string(dut->rs1_prov_hit_o));

  // 5. Soft memory-preview hint (TTL check + occupancy tie-break)
  ClearInputs(dut);
  dut->req_valid_i = 1;
  dut->req_pc_i = pc_bg;  // criticality=0 -> prefers T_PATH (clusters 2,3)
  dut->req_is_mem_i = 1;
  dut->mem_hint_valid_i = 1;
  dut->mem_hint_cluster_i = 3;
  dut->mem_hint_ttl_i = 0;  // expired TTL!
  dut->eval();
  ExpectCheck(rep, dut->path_class_o == 1 && dut->dst_cluster_o == 2,
              "mem_hint_ttl_zero_ignored",
              "TTL=0 hint ignored; lowest T-cluster 2 wins tie-break",
              "path=" + std::to_string(dut->path_class_o) +
                  " clus=" + std::to_string(dut->dst_cluster_o));

  dut->mem_hint_ttl_i = 3;  // valid TTL!
  dut->eval();
  ExpectCheck(rep, dut->path_class_o == 1 && dut->dst_cluster_o == 3,
              "mem_hint_valid_steers", "valid mem_hint steers to cluster 3",
              "clus=" + std::to_string(dut->dst_cluster_o));

  // Occupancy override when no hint
  dut->mem_hint_valid_i = 0;
  dut->cluster_occ_i = PackOcc(0, 0, 5, 1);  // cluster 2 loaded, cluster 3 light
  dut->eval();
  ExpectCheck(rep, dut->path_class_o == 1 && dut->dst_cluster_o == 3,
              "occupancy_steers_least_loaded", "cluster 3 wins (occ 1 < 5)",
              "clus=" + std::to_string(dut->dst_cluster_o));

  // 6. Mandatory fairness: age_escape at uop_age_i >= AGE_ESCAPE_MAX & T_MIN_RESERVE
  ClearInputs(dut);
  dut->flush_i = 1;
  Step(dut, clk);
  dut->flush_i = 0;

  // 6a. Single aged op (uop_age_i == 8 == AGE_ESCAPE_MAX) with critical=3 must escape to T_PATH
  dut->req_valid_i = 1;
  dut->req_pc_i = pc_crit;
  dut->uop_age_i = 8;
  dut->eval();
  ExpectCheck(rep,
              dut->age_escape_o == 1 && dut->path_class_o == 1 &&
                  dut->dst_cluster_o >= 2,
              "age_escape_single_old_uop",
              "age >= AGE_ESCAPE_MAX escapes critical=3 to T_PATH",
              "esc=" + std::to_string(dut->age_escape_o) +
                  " path=" + std::to_string(dut->path_class_o) +
                  " clus=" + std::to_string(dut->dst_cluster_o));
  Step(dut, clk);

  // 6b. Flood of 16 critical=3 ops with age=0: T_MIN_RESERVE must guarantee T_PATH service!
  ClearInputs(dut);
  dut->flush_i = 1;
  Step(dut, clk);
  dut->flush_i = 0;

  const uint32_t t_before = dut->o_t_grant_ctr_o;
  const uint32_t l_before = dut->o_l_grant_ctr_o;
  const uint32_t esc_before = dut->o_escape_ctr_o;

  dut->req_valid_i = 1;
  dut->req_pc_i = pc_crit;
  dut->uop_age_i = 0;
  for (int i = 0; i < 16; ++i) {
    Step(dut, clk);
  }
  dut->req_valid_i = 0;

  const uint32_t t_delta = dut->o_t_grant_ctr_o - t_before;
  const uint32_t l_delta = dut->o_l_grant_ctr_o - l_before;
  const uint32_t esc_delta = dut->o_escape_ctr_o - esc_before;

  ExpectCheck(rep, t_delta >= 2 && l_delta > 0 && esc_delta >= 2 && (t_delta + l_delta == 16),
              "fairness_crit3_flood_t_reserve",
              "T_PATH served >= T_MIN_RESERVE (2) during 16-op critical=3 flood",
              "t_delta=" + std::to_string(t_delta) +
                  " l_delta=" + std::to_string(l_delta) +
                  " esc_delta=" + std::to_string(esc_delta));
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
  Vmosaic_lt_classifier dut;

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
