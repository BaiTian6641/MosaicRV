// ============================================================================
// tb_imc.cpp -- MP-02 unit testbench for `mosaic_imc`.
//
// Verifies:
//   * Specialist last-addr+stride predictor trains strictly on validated demand
//     loads (never self-trained by preview, wrong-path, or faulted accesses)
//   * 16-entry store-set dependence hint table
//   * Physical-line coalescing keyed by {pa_line, mem_type, req_kind, coh_domain}
//     (VA aliases coalesce; same-VA different-PA never merge)
//   * Hard demand reservation (MSHR_N=8, DEMAND_RESERVE=3): preview capped at 5,
//     3 MSHRs always reserved for demand
//   * Demand promotion on coalescing onto an in-flight preview MSHR
//   * Selective waiter cancellation preserving demand/other waiters
//   * ABSORBING state draining late responses & exact conservation
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_imc.h"
#include "sim_common.h"

namespace {

void SetWide512Word(VlWide<16>& port, int word_idx, uint64_t val) {
  port[word_idx * 2]     = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[word_idx * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

void ClearInputs(Vmosaic_imc* dut) {
  dut->train_valid_i         = 0;
  dut->train_is_preview_i    = 0;
  dut->train_wrong_path_i    = 0;
  dut->train_fault_i         = 0;
  dut->train_pc_i            = 0;
  dut->train_va_i            = 0;
  dut->pred_query_valid_i    = 0;
  dut->pred_query_pc_i       = 0;
  dut->ss_train_valid_i      = 0;
  dut->ss_load_pc_i          = 0;
  dut->ss_store_id_i         = 0;
  dut->ss_clear_i            = 0;
  dut->ss_query_pc_i         = 0;
  dut->dem_req_valid_i       = 0;
  dut->dem_req_pa_i          = 0;
  dut->dem_req_va_i          = 0;
  dut->dem_req_mem_type_i    = 0;
  dut->dem_req_kind_i        = 0;
  dut->dem_req_coh_dom_i     = 0;
  dut->dem_req_waiter_id_i   = 0;
  dut->dem_req_waiter_gen_i  = 0;
  dut->dem_req_size_i        = 3;
  dut->dem_req_byte_mask_i   = 0xFF;
  dut->prev_req_valid_i      = 0;
  dut->prev_gate_ok_i        = 1;
  dut->prev_req_pa_i         = 0;
  dut->prev_req_va_i         = 0;
  dut->prev_req_mem_type_i   = 0;
  dut->prev_req_kind_i       = 0;
  dut->prev_req_coh_dom_i    = 0;
  dut->prev_req_waiter_id_i  = 0;
  dut->prev_req_waiter_gen_i = 0;
  dut->prev_req_size_i       = 3;
  dut->prev_req_byte_mask_i  = 0xFF;
  dut->preview_budget_i      = 16;
  dut->cancel_valid_i        = 0;
  dut->cancel_id_i           = 0;
  dut->cancel_gen_i          = 0;
  dut->mem_req_ready_i       = 0;
  dut->mem_resp_valid_i      = 0;
  dut->mem_resp_mshr_id_i    = 0;
  dut->mem_resp_fault_i      = 0;
  for (int w = 0; w < 8; ++w) {
    SetWide512Word(dut->mem_resp_data_i, w, 0);
  }
}

void Step(Vmosaic_imc* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  dut->clk_i = 0;
  dut->eval();
  if (!dut->rst_i) {
    rep->Check(dut->conservation_ok_o == 1, "conservation_ok_o holds before edge");
    rep->Check(dut->preview_inflight_cnt_o <= 5, "preview_inflight_cnt_o <= 5");
  }
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
  if (!dut->rst_i) {
    rep->Check(dut->conservation_ok_o == 1, "conservation_ok_o holds after edge");
    rep->Check(dut->preview_inflight_cnt_o <= 5, "preview_inflight_cnt_o <= 5 after edge");
  }
}

void Reset(Vmosaic_imc* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  ClearInputs(dut);
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk, rep);
  }
  dut->rst_i = 0;
  dut->clk_i = 0;
  dut->eval();
}

void RunImcSuite(Vmosaic_imc* dut,
                 mosaic::ClockDriver* clk,
                 mosaic::Reporter* rep) {
  Reset(dut, clk, rep);

  // 1. Specialist predictor: never self-trained by preview, wrong-path, or fault
  ClearInputs(dut);
  dut->train_valid_i      = 1;
  dut->train_is_preview_i = 1;
  dut->train_pc_i         = 0x80001004ULL;
  dut->train_va_i         = 0x10000ULL;
  Step(dut, clk, rep);

  dut->train_is_preview_i = 0;
  dut->train_wrong_path_i = 1;
  Step(dut, clk, rep);

  dut->train_wrong_path_i = 0;
  dut->train_fault_i      = 1;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->pred_query_valid_i = 1;
  dut->pred_query_pc_i    = 0x80001004ULL;
  dut->eval();
  rep->Check(dut->pred_train_ctr_o == 0 && dut->pred_hit_o == 0,
             "preview/wrong-path/fault do NOT train demand predictor");

  // Train with 3 valid demand accesses (stride +64)
  for (int i = 0; i < 3; ++i) {
    ClearInputs(dut);
    dut->train_valid_i = 1;
    dut->train_pc_i    = 0x80001004ULL;
    dut->train_va_i    = 0x20000ULL + static_cast<uint64_t>(i) * 64ULL;
    Step(dut, clk, rep);
  }
  ClearInputs(dut);
  dut->pred_query_valid_i = 1;
  dut->pred_query_pc_i    = 0x80001004ULL;
  dut->eval();
  rep->Check(dut->pred_hit_o == 1 && dut->pred_conf_o == 2 &&
                 dut->pred_use_stride_o == 1 && dut->pred_va_o == 0x200c0ULL,
             "demand-trained stride chooser hits and predicts +64");

  // Store-set dependence table
  ClearInputs(dut);
  dut->ss_train_valid_i = 1;
  dut->ss_load_pc_i     = 0x80001010ULL;
  dut->ss_store_id_i    = 0x2A;
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->ss_query_pc_i = 0x80001010ULL;
  dut->eval();
  rep->Check(dut->ss_hint_valid_o == 1 && dut->ss_hint_store_id_o == 0x2A,
             "16-entry store-set table returns trained store dependence hint");

  // 2. Physical-line coalescing: VA aliases merge, VA homonyms with different PA do NOT
  ClearInputs(dut);
  dut->prev_req_valid_i      = 1;
  dut->prev_req_pa_i         = 0x80004008ULL;  // offset 8
  dut->prev_req_va_i         = 0x00010008ULL;
  dut->prev_req_waiter_id_i  = 1;
  dut->prev_req_waiter_gen_i = 1;
  dut->prev_req_size_i       = 2;  // 4B
  dut->prev_req_byte_mask_i  = 0x0F;
  dut->eval();
  rep->Check(dut->prev_accepted_o == 1 && dut->prev_coalesced_o == 0,
             "first preview allocates MSHR");
  Step(dut, clk, rep);

  // Different VA (0x00090018), SAME PA line (0x80004018) -> MUST coalesce!
  ClearInputs(dut);
  dut->prev_req_valid_i      = 1;
  dut->prev_req_pa_i         = 0x80004018ULL;  // offset 24
  dut->prev_req_va_i         = 0x00090018ULL;  // different VA line!
  dut->prev_req_waiter_id_i  = 2;
  dut->prev_req_waiter_gen_i = 3;
  dut->prev_req_size_i       = 3;  // 8B
  dut->prev_req_byte_mask_i  = 0xFF;
  dut->eval();
  rep->Check(dut->prev_accepted_o == 1 && dut->prev_coalesced_o == 1,
             "virtual alias on same PA line coalesces onto existing MSHR");
  Step(dut, clk, rep);
  rep->Check(dut->inflight_cnt_o == 1, "still only 1 physical MSHR in flight after VA alias merge");

  // SAME VA line (0x00010000), DIFFERENT PA line (0x80005000) -> MUST NOT coalesce!
  ClearInputs(dut);
  dut->prev_req_valid_i      = 1;
  dut->prev_req_pa_i         = 0x80005000ULL;
  dut->prev_req_va_i         = 0x00010000ULL;
  dut->prev_req_waiter_id_i  = 3;
  dut->prev_req_waiter_gen_i = 1;
  dut->eval();
  rep->Check(dut->prev_accepted_o == 1 && dut->prev_coalesced_o == 0,
             "same VA mapped to different PA does NOT coalesce");
  Step(dut, clk, rep);
  rep->Check(dut->inflight_cnt_o == 2, "2 distinct physical MSHRs allocated");

  // Issue both on bus & complete MSHR 0 -> verify both independent waiters get their exact data!
  ClearInputs(dut);
  dut->mem_req_ready_i = 1;
  Step(dut, clk, rep);  // issues MSHR 0
  Step(dut, clk, rep);  // issues MSHR 1

  ClearInputs(dut);
  dut->mem_resp_valid_i   = 1;
  dut->mem_resp_mshr_id_i = 0;
  SetWide512Word(dut->mem_resp_data_i, 1, 0xCAFEBABE12345678ULL);  // offset 8
  SetWide512Word(dut->mem_resp_data_i, 3, 0xDEADBEEF87654321ULL);  // offset 24
  dut->eval();
  const uint64_t w0_data = mosaic::PackedField(dut->resp_data_o, 0, 64);
  const uint64_t w1_data = mosaic::PackedField(dut->resp_data_o, 1, 64);
  const uint32_t w0_id   = static_cast<uint32_t>(mosaic::PackedField(dut->resp_waiter_id_o, 0, 8));
  const uint32_t w1_id   = static_cast<uint32_t>(mosaic::PackedField(dut->resp_waiter_id_o, 1, 8));
  const uint32_t w0_bmk  = static_cast<uint32_t>(mosaic::PackedField(dut->resp_byte_mask_o, 0, 8));
  const uint32_t w1_bmk  = static_cast<uint32_t>(mosaic::PackedField(dut->resp_byte_mask_o, 1, 8));
  rep->Check((dut->resp_valid_o & 0x3) == 0x3 && w0_id == 1 && w1_id == 2 &&
                 w0_bmk == 0x0F && w1_bmk == 0xFF &&
                 w0_data == 0x12345678ULL && w1_data == 0xDEADBEEF87654321ULL,
             "coalesced waiters receive independent id, byte_mask, offset, size, data");
  Step(dut, clk, rep);

  // Drain MSHR 1 too
  ClearInputs(dut);
  dut->mem_resp_valid_i   = 1;
  dut->mem_resp_mshr_id_i = 1;
  Step(dut, clk, rep);
  rep->Check(dut->inflight_cnt_o == 0, "all MSHRs drained to 0");

  // 3. Hard demand reservation: fill 5 preview MSHRs, 6th preview rejects, 3 demand accepted
  for (int i = 0; i < 5; ++i) {
    ClearInputs(dut);
    dut->prev_req_valid_i     = 1;
    dut->prev_req_pa_i        = 0x80010000ULL + static_cast<uint64_t>(i) * 64ULL;
    dut->prev_req_va_i        = 0x40000ULL + static_cast<uint64_t>(i) * 64ULL;
    dut->prev_req_waiter_id_i = static_cast<uint8_t>(20 + i);
    dut->eval();
    rep->Check(dut->prev_accepted_o == 1, "preview slot " + std::to_string(i) + " accepted");
    Step(dut, clk, rep);
  }
  rep->Check(dut->preview_inflight_cnt_o == 5 && dut->free_mshr_cnt_o == 3,
             "5 previews in flight leaving DEMAND_RESERVE=3 free");

  // 6th preview MUST reject!
  ClearInputs(dut);
  dut->prev_req_valid_i     = 1;
  dut->prev_req_pa_i        = 0x80020000ULL;
  dut->prev_req_va_i        = 0x50000ULL;
  dut->prev_req_waiter_id_i = 30;
  dut->eval();
  rep->Check(dut->prev_rejected_o == 1 && dut->prev_accepted_o == 0,
             "6th preview rejected by hard DEMAND_RESERVE=3");
  Step(dut, clk, rep);

  // 3 demands MUST succeed into reserved slots!
  for (int i = 0; i < 3; ++i) {
    ClearInputs(dut);
    dut->dem_req_valid_i     = 1;
    dut->dem_req_pa_i        = 0x80030000ULL + static_cast<uint64_t>(i) * 64ULL;
    dut->dem_req_va_i        = 0x60000ULL + static_cast<uint64_t>(i) * 64ULL;
    dut->dem_req_waiter_id_i = static_cast<uint8_t>(40 + i);
    dut->eval();
    rep->Check(dut->dem_req_ready_o == 1, "reserved demand slot " + std::to_string(i) + " ready");
    Step(dut, clk, rep);
  }
  rep->Check(dut->inflight_cnt_o == 8 && dut->free_mshr_cnt_o == 0 &&
                 dut->preview_inflight_cnt_o == 5,
             "all 8 MSHRs usable with 3 demand slots strictly protected");

  // Drain all 8 MSHRs
  for (int i = 0; i < 8; ++i) {
    ClearInputs(dut);
    dut->mem_req_ready_i = 1;
    Step(dut, clk, rep);
  }
  for (int i = 0; i < 8; ++i) {
    ClearInputs(dut);
    dut->mem_resp_valid_i   = 1;
    dut->mem_resp_mshr_id_i = static_cast<uint8_t>(i);
    Step(dut, clk, rep);
  }
  rep->Check(dut->inflight_cnt_o == 0, "drained all 8 MSHRs");

  // 4. Demand promotion + selective waiter cancel + ABSORBING
  //    Preview A (id=50, gen=1) + Preview B (id=51, gen=1) on line 0x80040000
  ClearInputs(dut);
  dut->prev_req_valid_i      = 1;
  dut->prev_req_pa_i         = 0x80040000ULL;
  dut->prev_req_va_i         = 0x70000ULL;
  dut->prev_req_waiter_id_i  = 50;
  dut->prev_req_waiter_gen_i = 1;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->prev_req_valid_i      = 1;
  dut->prev_req_pa_i         = 0x80040010ULL;
  dut->prev_req_va_i         = 0x70010ULL;
  dut->prev_req_waiter_id_i  = 51;
  dut->prev_req_waiter_gen_i = 1;
  Step(dut, clk, rep);

  // Demand C (id=52, gen=2) coalesces -> promotes priority!
  ClearInputs(dut);
  dut->dem_req_valid_i      = 1;
  dut->dem_req_pa_i         = 0x80040020ULL;
  dut->dem_req_va_i         = 0x70020ULL;
  dut->dem_req_waiter_id_i  = 52;
  dut->dem_req_waiter_gen_i = 2;
  dut->eval();
  rep->Check(dut->dem_coalesced_o == 1 && dut->dem_promoted_o == 1 &&
                 dut->inflight_cnt_o == 1,
             "demand joining preview promotes MSHR without duplicate bus tx");
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->eval();
  rep->Check(dut->mem_req_demand_prio_o == 1 && dut->inflight_cnt_o == 1,
             "promoted MSHR raises mem_req_demand_prio_o on bus port");

  // Cancel ONLY preview waiter 50 -> waiter 51 and demand waiter 52 MUST survive!
  ClearInputs(dut);
  dut->cancel_valid_i = 1;
  dut->cancel_id_i    = 50;
  dut->cancel_gen_i   = 1;
  Step(dut, clk, rep);

  // Issue & complete MSHR 0
  ClearInputs(dut);
  dut->mem_req_ready_i = 1;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->mem_resp_valid_i   = 1;
  dut->mem_resp_mshr_id_i = 0;
  SetWide512Word(dut->mem_resp_data_i, 2, 0x1111222233334444ULL);  // offset 0x10
  SetWide512Word(dut->mem_resp_data_i, 4, 0x5555666677778888ULL);  // offset 0x20
  dut->eval();
  rep->Check((dut->resp_valid_o & 0x1) == 0 && (dut->resp_valid_o & 0x6) == 0x6 &&
                 dut->resp_demand_promoted_o == 1 &&
                 ((dut->resp_is_demand_o & 0x4) == 0x4),
             "cancelling preview waiter 50 preserves waiter 51 and demand waiter 52");
  Step(dut, clk, rep);

  // 5. All waiters cancel while issued -> ABSORBING -> late response frees & counts absorbed
  ClearInputs(dut);
  dut->prev_req_valid_i      = 1;
  dut->prev_req_pa_i         = 0x80050000ULL;
  dut->prev_req_va_i         = 0x80000ULL;
  dut->prev_req_waiter_id_i  = 60;
  dut->prev_req_waiter_gen_i = 4;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->mem_req_ready_i = 1;  // issued on bus
  Step(dut, clk, rep);

  const uint32_t abs_before = dut->absorbed_ctr_o;
  ClearInputs(dut);
  dut->cancel_valid_i = 1;
  dut->cancel_id_i    = 60;
  dut->cancel_gen_i   = 4;
  Step(dut, clk, rep);
  rep->Check((dut->mshr_state_flat_o & 0x3) == 2 && dut->inflight_cnt_o == 1 &&
                 dut->absorbed_ctr_o == abs_before,
             "cancelling all waiters while in flight transitions MSHR to ABSORBING");

  // Late response arrives -> absorbed!
  ClearInputs(dut);
  dut->mem_resp_valid_i   = 1;
  dut->mem_resp_mshr_id_i = 0;
  dut->eval();
  rep->Check(dut->resp_valid_o == 0, "absorbing MSHR produces zero waiter responses");
  Step(dut, clk, rep);
  rep->Check((dut->mshr_state_flat_o & 0x3) == 0 && dut->inflight_cnt_o == 0 &&
                 dut->absorbed_ctr_o == abs_before + 1,
             "late response frees ABSORBING MSHR and increments absorbed_ctr_o once");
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
  Vmosaic_imc dut;

  RunImcSuite(&dut, &clk, &reporter);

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
