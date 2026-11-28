// ============================================================================
// tb_qmap_sec.cpp -- CASE=unconv.qmap_security_spec
//
// Wave 10D-4 QMAP security-domain isolation & per-line token snoop checks:
//   1. Cross-domain isolation on mosaic_imc + mosaic_mpp_gate:
//      - Train on PC=0x80001000 under sec_dom_tag=0x00010001; confirm hit.
//      - Switch to sec_dom_tag=0x00010002 (no sec_domain_chg pulse); assert
//        pred_hit_o==0 and mic_hit_o==0 (kills MOSAIC_QMAP_MUTANT_CROSS_DOM).
//      - Pulse sec_ctx_flush_i under original domain; assert predictors flush.
//   2. Per-line store/snoop invalidation on mosaic_preview_token:
//      - Create/issue/respond/attach tokens A (line PA_A) and B (line PA_B).
//      - Pulse snoop_wr_valid_i on PA_A line (same cur_line_ver_i).
//      - Token B MUST validate PASS; Token A MUST FALLBACK
//        (kills MOSAIC_QMAP_MUTANT_SKIP_LINE_SNOOP).
//      - Verify snoop_wr_all_i invalidates remaining live tokens cleanly and
//        token conservation holds throughout.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_qmap_sec_tb.h"
#include "sim_common.h"

using mosaic::Options;
using mosaic::Reporter;

namespace {

void ClearInputs(Vmosaic_qmap_sec_tb& dut) {
  dut.sec_ctx_flush_i = 0;
  dut.mpp_train_valid_i = 0;
  dut.mpp_train_pc_i = 0;
  dut.mpp_train_insn_i = 0;
  dut.mpp_train_va_i = 0;
  dut.mpp_fetch_valid_i = 0;
  dut.mpp_fetch_pc_i = 0;
  dut.mpp_fetch_insn_i = 0;
  dut.mpp_fetch_pred_va_valid_i = 0;
  dut.mpp_fetch_pred_va_i = 0;

  dut.imc_train_valid_i = 0;
  dut.imc_train_pc_i = 0;
  dut.imc_train_va_i = 0;
  dut.imc_pred_query_valid_i = 0;
  dut.imc_pred_query_pc_i = 0;

  dut.tok_create_valid_i = 0;
  dut.tok_create_occ_id_i = 0;
  dut.tok_create_occ_gen_i = 0;
  dut.tok_create_pred_pa_i = 0;
  dut.tok_create_size_i = 3;
  dut.tok_create_line_ver_i = 5;

  dut.tok_issue_valid_i = 0;
  dut.tok_issue_slot_i = 0;
  dut.tok_issue_tok_gen_i = 0;

  dut.tok_resp_valid_i = 0;
  dut.tok_resp_slot_i = 0;
  dut.tok_resp_tok_gen_i = 0;
  dut.tok_resp_data_i = 0;
  dut.tok_resp_line_ver_i = 5;

  dut.tok_attach_valid_i = 0;
  dut.tok_attach_slot_i = 0;
  dut.tok_attach_tok_gen_i = 0;
  dut.tok_attach_occ_id_i = 0;
  dut.tok_attach_occ_gen_i = 0;

  dut.tok_val_valid_i = 0;
  dut.tok_val_slot_i = 0;
  dut.tok_val_tok_gen_i = 0;
  dut.tok_val_occ_id_i = 0;
  dut.tok_val_occ_gen_i = 0;
  dut.tok_val_actual_pa_i = 0;
  dut.tok_val_actual_size_i = 3;
  dut.tok_cur_line_ver_i = 5;

  dut.tok_snoop_wr_valid_i = 0;
  dut.tok_snoop_wr_pa_line_i = 0;
  dut.tok_snoop_wr_all_i = 0;
}

void Tick(Vmosaic_qmap_sec_tb& dut) {
  dut.clk_i = 0;
  dut.eval();
  dut.clk_i = 1;
  dut.eval();
  dut.clk_i = 0;
  dut.eval();
}

}  // namespace

int main(int argc, char** argv) {
  Options options;
  std::string err;
  if (!Options::Parse(argc, argv, &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());

  Vmosaic_qmap_sec_tb dut;
  ClearInputs(dut);
  dut.sec_dom_tag_i = 0x00010001u;
  dut.rst_i = 1;
  for (int i = 0; i < 4; ++i) Tick(dut);
  dut.rst_i = 0;
  Tick(dut);

  constexpr uint64_t kPc = 0x80001000ull;
  constexpr uint32_t kLdInsn = 0x0005b503u;  // ld a0, 0(a1)
  constexpr uint64_t kVa0 = 0x80020000ull;
  constexpr uint64_t kVa1 = 0x80020008ull;
  constexpr uint32_t kDomA = 0x00010001u;
  constexpr uint32_t kDomB = 0x00010002u;

  // ---- Phase 1: Security-domain isolation (IMC + MPP Gate) ----
  dut.sec_dom_tag_i = kDomA;
  for (int t = 0; t < 3; ++t) {
    ClearInputs(dut);
    dut.sec_dom_tag_i = kDomA;
    dut.imc_train_valid_i = 1;
    dut.imc_train_pc_i = kPc;
    dut.imc_train_va_i = (t == 0) ? kVa0 : (kVa0 + uint64_t(t) * 8ull);
    dut.mpp_train_valid_i = 1;
    dut.mpp_train_pc_i = kPc;
    dut.mpp_train_insn_i = kLdInsn;
    dut.mpp_train_va_i = kVa1;
    Tick(dut);
  }

  // Same domain MUST hit in both IMC and MPP Gate
  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.imc_pred_query_valid_i = 1;
  dut.imc_pred_query_pc_i = kPc;
  dut.mpp_fetch_valid_i = 1;
  dut.mpp_fetch_pc_i = kPc;
  dut.mpp_fetch_insn_i = kLdInsn;
  dut.mpp_fetch_pred_va_valid_i = 1;
  dut.mpp_fetch_pred_va_i = kVa1;
  dut.eval();
  const bool same_dom_hit = (dut.imc_pred_hit_o == 1) && (dut.mpp_mic_hit_o == 1) &&
                            (dut.mpp_ptw_trigger_o == 0) && (dut.mpp_ad_update_o == 0);
  reporter.Check(same_dom_hit,
                 "qmap-sec-same-domain-hit: imc_hit=" + std::to_string(dut.imc_pred_hit_o) +
                 " mpp_hit=" + std::to_string(dut.mpp_mic_hit_o));

  // Cross domain MUST miss (no sec_domain_chg_i pulse) -> kills MOSAIC_QMAP_MUTANT_CROSS_DOM
  dut.sec_dom_tag_i = kDomB;
  dut.eval();
  const bool cross_dom_miss = (dut.imc_pred_hit_o == 0) && (dut.mpp_mic_hit_o == 0);
  reporter.Check(cross_dom_miss,
                 "qmap-sec-cross-domain-miss: imc_hit=" + std::to_string(dut.imc_pred_hit_o) +
                 " mpp_hit=" + std::to_string(dut.mpp_mic_hit_o));

  // Explicit sec_ctx_flush_i MUST invalidate entries even when returning to DomA
  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.sec_ctx_flush_i = 1;
  Tick(dut);

  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.imc_pred_query_valid_i = 1;
  dut.imc_pred_query_pc_i = kPc;
  dut.mpp_fetch_valid_i = 1;
  dut.mpp_fetch_pc_i = kPc;
  dut.mpp_fetch_insn_i = kLdInsn;
  dut.mpp_fetch_pred_va_valid_i = 1;
  dut.mpp_fetch_pred_va_i = kVa1;
  dut.eval();
  const bool flush_cleared = (dut.imc_pred_hit_o == 0) && (dut.mpp_mic_hit_o == 0);
  reporter.Check(flush_cleared,
                 "qmap-sec-ctx-flush-clears: imc_hit=" + std::to_string(dut.imc_pred_hit_o) +
                 " mpp_hit=" + std::to_string(dut.mpp_mic_hit_o));

  // ---- Phase 2: Per-line store/snoop invalidation (Preview Token) ----
  auto make_ready_token = [&](uint16_t occ_id, uint8_t occ_gen, uint64_t pa, uint64_t data,
                              uint8_t* slot_out, uint8_t* gen_out) -> bool {
    ClearInputs(dut);
    dut.sec_dom_tag_i = kDomA;
    dut.tok_create_valid_i = 1;
    dut.tok_create_occ_id_i = occ_id;
    dut.tok_create_occ_gen_i = occ_gen;
    dut.tok_create_pred_pa_i = pa;
    dut.tok_create_size_i = 3;
    dut.tok_create_line_ver_i = 5;
    dut.eval();
    if (!dut.tok_create_ack_o) return false;
    *slot_out = dut.tok_create_slot_o;
    *gen_out = dut.tok_create_tok_gen_o;
    Tick(dut);

    // Issue GATED -> IN_FLIGHT
    ClearInputs(dut);
    dut.sec_dom_tag_i = kDomA;
    dut.tok_issue_valid_i = 1;
    dut.tok_issue_slot_i = *slot_out;
    dut.tok_issue_tok_gen_i = *gen_out;
    Tick(dut);

    // Response arrival -> READY
    ClearInputs(dut);
    dut.sec_dom_tag_i = kDomA;
    dut.tok_resp_valid_i = 1;
    dut.tok_resp_slot_i = *slot_out;
    dut.tok_resp_tok_gen_i = *gen_out;
    dut.tok_resp_data_i = data;
    dut.tok_resp_line_ver_i = 5;
    Tick(dut);

    // Attach occurrence
    ClearInputs(dut);
    dut.sec_dom_tag_i = kDomA;
    dut.tok_attach_valid_i = 1;
    dut.tok_attach_slot_i = *slot_out;
    dut.tok_attach_tok_gen_i = *gen_out;
    dut.tok_attach_occ_id_i = occ_id;
    dut.tok_attach_occ_gen_i = occ_gen;
    Tick(dut);
    return true;
  };

  constexpr uint64_t kPaA = 0x80030008ull;
  constexpr uint64_t kPaB = 0x80030048ull;
  constexpr uint64_t kPaC = 0x80030088ull;
  constexpr uint64_t kDataA = 0x1122334455667788ull;
  constexpr uint64_t kDataB = 0xaabbccddeeff0011ull;
  constexpr uint64_t kDataC = 0xfeedfacecafebeefull;

  uint8_t slotA = 0, genA = 0, slotB = 0, genB = 0, slotC = 0, genC = 0;
  const bool mk_ok = make_ready_token(1, 1, kPaA, kDataA, &slotA, &genA) &&
                     make_ready_token(2, 1, kPaB, kDataB, &slotB, &genB) &&
                     make_ready_token(3, 1, kPaC, kDataC, &slotC, &genC);
  reporter.Check(mk_ok, "tok-create-three-tokens");

  // Snoop write strictly to PA_A's 64B line (keep cur_line_ver_i unchanged = 5)
  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.tok_snoop_wr_valid_i = 1;
  dut.tok_snoop_wr_pa_line_i = (kPaA >> 6);
  Tick(dut);

  // Validate Token B (different line) -> MUST PASS
  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.tok_val_valid_i = 1;
  dut.tok_val_slot_i = slotB;
  dut.tok_val_tok_gen_i = genB;
  dut.tok_val_occ_id_i = 2;
  dut.tok_val_occ_gen_i = 1;
  dut.tok_val_actual_pa_i = kPaB;
  dut.tok_val_actual_size_i = 3;
  dut.tok_cur_line_ver_i = 5;
  dut.eval();
  const bool tok_b_pass = (dut.tok_val_pass_o == 1) && (dut.tok_val_fallback_o == 0) &&
                          (dut.tok_val_data_o == kDataB);
  Tick(dut);
  reporter.Check(tok_b_pass, "tok-other-line-survives-snoop");

  // Validate Token A (snooped line) -> MUST FALLBACK (kills MOSAIC_QMAP_MUTANT_SKIP_LINE_SNOOP)
  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.tok_val_valid_i = 1;
  dut.tok_val_slot_i = slotA;
  dut.tok_val_tok_gen_i = genA;
  dut.tok_val_occ_id_i = 1;
  dut.tok_val_occ_gen_i = 1;
  dut.tok_val_actual_pa_i = kPaA;
  dut.tok_val_actual_size_i = 3;
  dut.tok_cur_line_ver_i = 5;
  dut.eval();
  const bool tok_a_fb = (dut.tok_val_pass_o == 0) && (dut.tok_val_fallback_o == 1);
  Tick(dut);
  reporter.Check(tok_a_fb,
                 "tok-snooped-line-must-fallback: pass=" + std::to_string(dut.tok_val_pass_o) +
                 " fb=" + std::to_string(dut.tok_val_fallback_o));

  // Snoop-all MUST invalidate remaining Token C
  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.tok_snoop_wr_valid_i = 1;
  dut.tok_snoop_wr_all_i = 1;
  Tick(dut);

  ClearInputs(dut);
  dut.sec_dom_tag_i = kDomA;
  dut.tok_val_valid_i = 1;
  dut.tok_val_slot_i = slotC;
  dut.tok_val_tok_gen_i = genC;
  dut.tok_val_occ_id_i = 3;
  dut.tok_val_occ_gen_i = 1;
  dut.tok_val_actual_pa_i = kPaC;
  dut.tok_val_actual_size_i = 3;
  dut.tok_cur_line_ver_i = 5;
  dut.eval();
  const bool tok_c_fb = (dut.tok_val_pass_o == 0) && (dut.tok_val_fallback_o == 1);
  Tick(dut);
  reporter.Check(tok_c_fb, "tok-snoop-all-must-fallback");

  const bool cons_ok = (dut.tok_conservation_ok_o == 1);
  reporter.Check(cons_ok, "tok-conservation-ok");

  dut.final();
  const bool all_ok = same_dom_hit && cross_dom_miss && flush_cleared && mk_ok &&
                      tok_b_pass && tok_a_fb && tok_c_fb && cons_ok &&
                      (reporter.failures() == 0);
  return reporter.Finish(all_ok ? "PASS" : "FAIL",
                         "qmap_sec_dom=" + std::string(cross_dom_miss ? "isolated" : "LEAK") +
                         " line_snoop=" + std::string(tok_a_fb ? "enforced" : "LEAK"));
}
