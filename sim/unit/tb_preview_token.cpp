// ============================================================================
// tb_preview_token.cpp -- MP-03 unit testbench for `mosaic_preview_token`.
//
// Verifies:
//   * Full FSM lifecycle:
//       FREE -> GATED -> IN_FLIGHT -> READY <-> ATTACHED -> VALIDATED -> CONSUMED -> FREE
//       (testing both response-before-attach and attach-before-response interleavings)
//   * CANCEL_DRAIN absorbs in-flight response before slot/gen reuse (ABA prevention)
//   * Real-AGU/LSQ validation requires ALL fields & generations:
//       tok_live, tok_gen, occ_id, occ_gen, actual_pa, actual_size,
//       asid_gen, perm_gen, line_ver, !sq_older_overlap_i, !sq_unresolved_older_i
//     Failure asserts val_fallback_o = 1
//   * Conservation invariant: created_ctr_o == live_ctr_o + consumed_ctr_o + dropped_ctr_o
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_preview_token.h"
#include "sim_common.h"

namespace {

enum TokState : uint32_t {
  kFree        = 0,
  kGated       = 1,
  kInFlight    = 2,
  kReady       = 3,
  kAttached    = 4,
  kValidated   = 5,
  kConsumed    = 6,
  kCancelDrain = 7,
};

void ClearInputs(Vmosaic_preview_token* dut) {
  dut->create_valid_i         = 0;
  dut->create_occ_id_i        = 0;
  dut->create_occ_gen_i       = 0;
  dut->create_pred_va_i       = 0;
  dut->create_pred_pa_i       = 0;
  dut->create_size_i          = 3;
  dut->create_asid_gen_i      = 1;
  dut->create_perm_gen_i      = 1;
  dut->create_line_ver_i      = 1;
  dut->issue_valid_i          = 0;
  dut->issue_slot_i           = 0;
  dut->issue_tok_gen_i        = 0;
  dut->resp_valid_i           = 0;
  dut->resp_slot_i            = 0;
  dut->resp_tok_gen_i         = 0;
  dut->resp_data_i            = 0;
  dut->resp_line_ver_i        = 1;
  dut->resp_fault_i           = 0;
  dut->attach_valid_i         = 0;
  dut->attach_slot_i          = 0;
  dut->attach_tok_gen_i       = 0;
  dut->attach_occ_id_i        = 0;
  dut->attach_occ_gen_i       = 0;
  dut->attach_rob_idx_i       = 0;
  dut->attach_attempt_gen_i   = 0;
  dut->val_valid_i            = 0;
  dut->val_slot_i             = 0;
  dut->val_tok_gen_i          = 0;
  dut->val_occ_id_i           = 0;
  dut->val_occ_gen_i          = 0;
  dut->val_rob_idx_i          = 0;
  dut->val_attempt_gen_i      = 0;
  dut->val_actual_pa_i        = 0;
  dut->val_actual_size_i      = 3;
  dut->cur_asid_gen_i         = 1;
  dut->cur_perm_gen_i         = 1;
  dut->cur_line_ver_i         = 1;
  dut->sq_older_overlap_i     = 0;
  dut->sq_unresolved_older_i  = 0;
  dut->consume_valid_i        = 0;
  dut->consume_slot_i         = 0;
  dut->consume_tok_gen_i      = 0;
  dut->cancel_valid_i         = 0;
  dut->cancel_all_i           = 0;
  dut->cancel_by_occ_i        = 0;
  dut->cancel_slot_i          = 0;
  dut->cancel_tok_gen_i       = 0;
  dut->cancel_occ_id_i        = 0;
  dut->cancel_occ_gen_i       = 0;
  dut->dbg_slot_i             = 0;
}

void Step(Vmosaic_preview_token* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  dut->clk_i = 0;
  dut->eval();
  if (!dut->rst_i) {
    rep->Check(dut->conservation_ok_o == 1, "token conservation holds before edge");
  }
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
  if (!dut->rst_i) {
    rep->Check(dut->conservation_ok_o == 1, "token conservation holds after edge");
  }
}

void Reset(Vmosaic_preview_token* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  ClearInputs(dut);
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk, rep);
  }
  dut->rst_i = 0;
  dut->clk_i = 0;
  dut->eval();
}

void RunTokenSuite(Vmosaic_preview_token* dut,
                   mosaic::ClockDriver* clk,
                   mosaic::Reporter* rep) {
  Reset(dut, clk, rep);

  // 1. Happy path A: FREE -> GATED -> IN_FLIGHT -> READY -> ATTACHED -> VALIDATED -> CONSUMED -> FREE
  ClearInputs(dut);
  dut->create_valid_i    = 1;
  dut->create_occ_id_i   = 0x101;
  dut->create_occ_gen_i  = 1;
  dut->create_pred_va_i  = 0x10000ULL;
  dut->create_pred_pa_i  = 0x80001000ULL;
  dut->create_size_i     = 3;
  dut->create_asid_gen_i = 2;
  dut->create_perm_gen_i = 3;
  dut->create_line_ver_i = 5;
  dut->eval();
  const uint8_t s0   = dut->create_slot_o;
  const uint8_t gen0 = dut->create_tok_gen_o;
  rep->Check(dut->create_ack_o == 1, "create token 0 ack");
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kGated && dut->live_ctr_o == 1, "slot in GATED");

  // Issue GATED -> IN_FLIGHT
  dut->issue_valid_i   = 1;
  dut->issue_slot_i    = s0;
  dut->issue_tok_gen_i = gen0;
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kInFlight && dut->dbg_inflight_o == 1, "slot in IN_FLIGHT");

  // Response arrives before attach -> READY
  dut->resp_valid_i    = 1;
  dut->resp_slot_i     = s0;
  dut->resp_tok_gen_i  = gen0;
  dut->resp_data_i     = 0x1122334455667788ULL;
  dut->resp_line_ver_i = 5;
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kReady && dut->dbg_data_ready_o == 1,
             "IN_FLIGHT -> READY on response");

  // Attach -> ATTACHED
  dut->attach_valid_i       = 1;
  dut->attach_slot_i        = s0;
  dut->attach_tok_gen_i     = gen0;
  dut->attach_occ_id_i      = 0x101;
  dut->attach_occ_gen_i     = 1;
  dut->attach_rob_idx_i     = 7;
  dut->attach_attempt_gen_i = 2;
  dut->eval();
  rep->Check(dut->attach_ack_o == 1, "attach ack in READY");
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kAttached && dut->dbg_attached_o == 1,
             "READY -> ATTACHED");

  // Validate -> VALIDATED
  dut->val_valid_i       = 1;
  dut->val_slot_i        = s0;
  dut->val_tok_gen_i     = gen0;
  dut->val_occ_id_i      = 0x101;
  dut->val_occ_gen_i     = 1;
  dut->val_rob_idx_i     = 7;
  dut->val_attempt_gen_i = 2;
  dut->val_actual_pa_i   = 0x80001000ULL;
  dut->val_actual_size_i = 3;
  dut->cur_asid_gen_i    = 2;
  dut->cur_perm_gen_i    = 3;
  dut->cur_line_ver_i    = 5;
  dut->eval();
  rep->Check(dut->val_pass_o == 1 && dut->val_fallback_o == 0 &&
                 dut->val_data_o == 0x1122334455667788ULL,
             "real-AGU validation passes and delivers exact data");
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kValidated, "ATTACHED -> VALIDATED");

  // Consume -> CONSUMED -> FREE
  dut->consume_valid_i   = 1;
  dut->consume_slot_i    = s0;
  dut->consume_tok_gen_i = gen0;
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kConsumed && dut->consumed_ctr_o == 1 && dut->live_ctr_o == 0,
             "VALIDATED -> CONSUMED increments consumed_ctr_o");
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s0;
  dut->eval();
  rep->Check(dut->dbg_state_o == kFree, "CONSUMED -> FREE");

  // 2. Interleaved path B: IN_FLIGHT -> ATTACHED -> READY (attach arrives BEFORE response)
  ClearInputs(dut);
  dut->create_valid_i    = 1;
  dut->create_occ_id_i   = 0x202;
  dut->create_occ_gen_i  = 4;
  dut->create_pred_pa_i  = 0x80002000ULL;
  dut->create_asid_gen_i = 1;
  dut->create_perm_gen_i = 1;
  dut->create_line_ver_i = 9;
  dut->eval();
  const uint8_t s1   = dut->create_slot_o;
  const uint8_t gen1 = dut->create_tok_gen_o;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->issue_valid_i   = 1;
  dut->issue_slot_i    = s1;
  dut->issue_tok_gen_i = gen1;
  Step(dut, clk, rep);

  // Attach while still IN_FLIGHT
  ClearInputs(dut);
  dut->attach_valid_i       = 1;
  dut->attach_slot_i        = s1;
  dut->attach_tok_gen_i     = gen1;
  dut->attach_occ_id_i      = 0x202;
  dut->attach_occ_gen_i     = 4;
  dut->attach_rob_idx_i     = 11;
  dut->attach_attempt_gen_i = 1;
  dut->eval();
  rep->Check(dut->attach_ack_o == 1, "attach accepted while IN_FLIGHT");
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s1;
  dut->eval();
  rep->Check(dut->dbg_state_o == kAttached && dut->dbg_inflight_o == 1,
             "IN_FLIGHT -> ATTACHED while awaiting response");

  // Response arrives -> transitions ATTACHED -> READY (ready & attached both true!)
  ClearInputs(dut);
  dut->resp_valid_i    = 1;
  dut->resp_slot_i     = s1;
  dut->resp_tok_gen_i  = gen1;
  dut->resp_data_i     = 0xAABBCCDDEEFF0011ULL;
  dut->resp_line_ver_i = 9;
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s1;
  dut->eval();
  rep->Check(dut->dbg_state_o == kReady && dut->dbg_data_ready_o == 1 && dut->dbg_attached_o == 1,
             "ATTACHED -> READY when response arrives after attach");

  // Validate & fail SQ overlap check -> fallback=1! (Catches MOSAIC_TOK_MUTANT_SKIP_SQ_CHECK!)
  ClearInputs(dut);
  dut->val_valid_i          = 1;
  dut->val_slot_i           = s1;
  dut->val_tok_gen_i        = gen1;
  dut->val_occ_id_i         = 0x202;
  dut->val_occ_gen_i        = 4;
  dut->val_rob_idx_i        = 11;
  dut->val_attempt_gen_i    = 1;
  dut->val_actual_pa_i      = 0x80002000ULL;
  dut->val_actual_size_i    = 3;
  dut->cur_asid_gen_i       = 1;
  dut->cur_perm_gen_i       = 1;
  dut->cur_line_ver_i       = 9;
  dut->sq_older_overlap_i   = 1;
  dut->eval();
  rep->Check(dut->val_pass_o == 0 && dut->val_fallback_o == 1,
             "sq_older_overlap_i forces val_fallback_o=1");
  Step(dut, clk, rep);  // retires failed token to FREE

  // Test sq_unresolved_older_i too (create new token on s1)
  ClearInputs(dut);
  dut->create_valid_i    = 1;
  dut->create_occ_id_i   = 0x203;
  dut->create_occ_gen_i  = 5;
  dut->create_pred_pa_i  = 0x80002000ULL;
  dut->eval();
  const uint8_t s2   = dut->create_slot_o;
  const uint8_t gen2 = dut->create_tok_gen_o;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->issue_valid_i   = 1;
  dut->issue_slot_i    = s2;
  dut->issue_tok_gen_i = gen2;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->resp_valid_i   = 1;
  dut->resp_slot_i    = s2;
  dut->resp_tok_gen_i = gen2;
  dut->resp_data_i    = 0x9999888877776666ULL;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->attach_valid_i       = 1;
  dut->attach_slot_i        = s2;
  dut->attach_tok_gen_i     = gen2;
  dut->attach_occ_id_i      = 0x203;
  dut->attach_occ_gen_i     = 5;
  dut->attach_rob_idx_i     = 12;
  dut->attach_attempt_gen_i = 1;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->val_valid_i           = 1;
  dut->val_slot_i            = s2;
  dut->val_tok_gen_i         = gen2;
  dut->val_occ_id_i          = 0x203;
  dut->val_occ_gen_i         = 5;
  dut->val_rob_idx_i         = 12;
  dut->val_attempt_gen_i     = 1;
  dut->val_actual_pa_i       = 0x80002000ULL;
  dut->val_actual_size_i     = 3;
  dut->sq_unresolved_older_i = 1;
  dut->eval();
  rep->Check(dut->val_pass_o == 0 && dut->val_fallback_o == 1,
             "sq_unresolved_older_i forces val_fallback_o=1");
  Step(dut, clk, rep);

  // 3. CANCEL_DRAIN & ABA protection (catches MOSAIC_TOK_MUTANT_TAG_ONLY!)
  //    Create & issue on s2, cancel while in flight -> CANCEL_DRAIN!
  ClearInputs(dut);
  dut->create_valid_i    = 1;
  dut->create_occ_id_i   = 0x303;
  dut->create_occ_gen_i  = 7;
  dut->create_pred_pa_i  = 0x80003000ULL;
  dut->eval();
  const uint8_t s_aba   = dut->create_slot_o;
  const uint8_t gen_old = dut->create_tok_gen_o;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->issue_valid_i   = 1;
  dut->issue_slot_i    = s_aba;
  dut->issue_tok_gen_i = gen_old;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->cancel_valid_i   = 1;
  dut->cancel_slot_i    = s_aba;
  dut->cancel_tok_gen_i = gen_old;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->dbg_slot_i = s_aba;
  dut->eval();
  rep->Check(dut->dbg_state_o == kCancelDrain && dut->draining_ctr_o == 1 && dut->live_ctr_o == 0,
             "cancelled in-flight slot enters CANCEL_DRAIN to prevent ABA reuse");

  // Allocate another token while s_aba is in CANCEL_DRAIN -> MUST NOT get s_aba!
  ClearInputs(dut);
  dut->create_valid_i   = 1;
  dut->create_occ_id_i  = 0x304;
  dut->create_occ_gen_i = 1;
  dut->eval();
  const uint8_t s_other = dut->create_slot_o;
  const uint8_t gen_oth = dut->create_tok_gen_o;
  rep->Check(dut->create_ack_o == 1 && s_other != s_aba,
             "CANCEL_DRAIN quarantines slot from immediate reuse");
  Step(dut, clk, rep);

  // Cancel s_other cleanly
  ClearInputs(dut);
  dut->cancel_valid_i   = 1;
  dut->cancel_slot_i    = s_other;
  dut->cancel_tok_gen_i = gen_oth;
  Step(dut, clk, rep);

  // Stale/wrong-gen response does NOT release CANCEL_DRAIN
  ClearInputs(dut);
  dut->resp_valid_i   = 1;
  dut->resp_slot_i    = s_aba;
  dut->resp_tok_gen_i = static_cast<uint8_t>(gen_old + 5);
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s_aba;
  dut->eval();
  rep->Check(dut->dbg_state_o == kCancelDrain, "mismatched tok_gen response ignored in CANCEL_DRAIN");

  // Matching late response drains CANCEL_DRAIN -> FREE!
  ClearInputs(dut);
  dut->resp_valid_i   = 1;
  dut->resp_slot_i    = s_aba;
  dut->resp_tok_gen_i = gen_old;
  Step(dut, clk, rep);
  ClearInputs(dut);
  dut->dbg_slot_i = s_aba;
  dut->eval();
  rep->Check(dut->dbg_state_o == kFree && dut->draining_ctr_o == 0,
             "matching late response frees CANCEL_DRAIN slot");

  // 4. Stale tok_gen / occ_gen / PA / size / line_ver / asid_gen / perm_gen checks!
  ClearInputs(dut);
  dut->create_valid_i    = 1;
  dut->create_occ_id_i   = 0x400;
  dut->create_occ_gen_i  = 2;
  dut->create_pred_pa_i  = 0x80004000ULL;
  dut->create_size_i     = 3;
  dut->create_asid_gen_i = 10;
  dut->create_perm_gen_i = 20;
  dut->create_line_ver_i = 30;
  dut->eval();
  const uint8_t s_chk   = dut->create_slot_o;
  const uint8_t gen_new = dut->create_tok_gen_o;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->issue_valid_i   = 1;
  dut->issue_slot_i    = s_chk;
  dut->issue_tok_gen_i = gen_new;
  Step(dut, clk, rep);

  ClearInputs(dut);
  dut->resp_valid_i    = 1;
  dut->resp_slot_i     = s_chk;
  dut->resp_tok_gen_i  = gen_new;
  dut->resp_data_i     = 0x123456789ABCDEF0ULL;
  dut->resp_line_ver_i = 30;
  Step(dut, clk, rep);

  // Try attaching with STALE occ_gen -> must be rejected (catches MOSAIC_TOK_MUTANT_TAG_ONLY!)
  ClearInputs(dut);
  dut->attach_valid_i       = 1;
  dut->attach_slot_i        = s_chk;
  dut->attach_tok_gen_i     = gen_new;
  dut->attach_occ_id_i      = 0x400;
  dut->attach_occ_gen_i     = 1;  // stale occ_gen!
  dut->attach_rob_idx_i     = 3;
  dut->attach_attempt_gen_i = 1;
  dut->eval();
  rep->Check(dut->attach_ack_o == 0, "stale occ_gen rejected at attach");

  // Attach properly with matching gens
  dut->attach_occ_gen_i = 2;
  dut->eval();
  rep->Check(dut->attach_ack_o == 1, "matching occ_gen accepted at attach");
  Step(dut, clk, rep);

  // Validation with stale tok_gen (gen_new - 1) MUST fallback! (Catches MOSAIC_TOK_MUTANT_TAG_ONLY!)
  ClearInputs(dut);
  dut->val_valid_i       = 1;
  dut->val_slot_i        = s_chk;
  dut->val_tok_gen_i     = static_cast<uint8_t>(gen_new - 1);
  dut->val_occ_id_i      = 0x400;
  dut->val_occ_gen_i     = 2;
  dut->val_rob_idx_i     = 3;
  dut->val_attempt_gen_i = 1;
  dut->val_actual_pa_i   = 0x80004000ULL;
  dut->val_actual_size_i = 3;
  dut->cur_asid_gen_i    = 10;
  dut->cur_perm_gen_i    = 20;
  dut->cur_line_ver_i    = 30;
  dut->eval();
  rep->Check(dut->val_pass_o == 0 && dut->val_fallback_o == 1,
             "stale tok_gen rejected with val_fallback_o=1");

  // Check PA mismatch, size mismatch, asid_gen/perm_gen/line_ver mismatch (without clocking out!)
  dut->val_tok_gen_i   = gen_new;
  dut->val_actual_pa_i = 0x80004008ULL;
  dut->eval();
  rep->Check(dut->val_fallback_o == 1, "PA mismatch triggers val_fallback_o=1");
  dut->val_actual_pa_i   = 0x80004000ULL;
  dut->val_actual_size_i = 2;
  dut->eval();
  rep->Check(dut->val_fallback_o == 1, "size mismatch triggers val_fallback_o=1");
  dut->val_actual_size_i = 3;
  dut->cur_asid_gen_i    = 11;
  dut->eval();
  rep->Check(dut->val_fallback_o == 1, "asid_gen mismatch triggers val_fallback_o=1");
  dut->cur_asid_gen_i    = 10;
  dut->cur_perm_gen_i    = 21;
  dut->eval();
  rep->Check(dut->val_fallback_o == 1, "perm_gen mismatch triggers val_fallback_o=1");
  dut->cur_perm_gen_i    = 20;
  dut->cur_line_ver_i    = 31;
  dut->eval();
  rep->Check(dut->val_fallback_o == 1, "line_ver mismatch triggers val_fallback_o=1");

  // Now validate properly with all matching fields -> passes!
  dut->cur_line_ver_i = 30;
  dut->eval();
  rep->Check(dut->val_pass_o == 1 && dut->val_fallback_o == 0 &&
                 dut->val_data_o == 0x123456789ABCDEF0ULL,
             "all checks pass when every field matches");
  Step(dut, clk, rep);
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
  Vmosaic_preview_token dut;

  RunTokenSuite(&dut, &clk, &reporter);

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
