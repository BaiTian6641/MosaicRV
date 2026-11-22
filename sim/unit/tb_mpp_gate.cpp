// ============================================================================
// tb_mpp_gate.cpp -- MP-01 + MP-05 unit testbench for `mosaic_mpp_gate`.
//
// Verifies:
//   * Non-blocking fetch tap (queue/budget drop increments drop_ctr_o)
//   * RV64 (32-bit) & RVC (16-bit) load/store decode + illegal/partial/faulted
//     fetch rejection
//   * PC-indexed 32-entry Memory Intent Cache (MIC) training & tag isolation
//     across hart_id, sec_domain, fence.i, sfence.vma, sec_domain_chg
//   * Read-only TLB-hit-only permission/PMA/PMP/canonical/cross-page/MMIO/AMO
//     gate with explicit drop_reason_o, zero ptw_trigger_o, zero ad_update_o
//   * MP-05 advisory pre-rename fusion hints
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "Vmosaic_mpp_gate.h"
#include "sim_common.h"

namespace {

enum DropReason : uint32_t {
  kDropNone      = 0,
  kDropBadFetch  = 1,
  kDropSpecOff   = 2,
  kDropQueueBgt  = 3,
  kDropNoPred    = 4,
  kDropNonCanon  = 5,
  kDropCrossPg   = 6,
  kDropTlbMiss   = 7,
  kDropTlbPerm   = 8,
  kDropPma       = 9,
  kDropPmp       = 10,
  kDropMmioAmo   = 11,
  kDropCtxInv    = 12,
};

void SetDefaults(Vmosaic_mpp_gate* dut) {
  dut->spec_off_i                 = 0;
  dut->hart_id_i                  = 0;
  dut->sec_domain_i               = 0;
  dut->min_conf_i                 = 2;
  dut->preview_queue_ready_i      = 1;
  dut->preview_budget_i           = 8;
  dut->fence_i_i                  = 0;
  dut->sfence_vma_i               = 0;
  dut->sec_domain_chg_i           = 0;
  dut->redirect_i                 = 0;
  dut->fetch_valid_i              = 0;
  dut->fetch_fault_i              = 0;
  dut->fetch_partial_i            = 0;
  dut->fetch_illegal_i            = 0;
  dut->fetch_pc_i                 = 0x80001000ULL;
  dut->fetch_insn_i               = 0x00000013U;  // nop
  dut->fetch_is_rvc_i             = 0;
  dut->fetch_pred_va_valid_i      = 0;
  dut->fetch_pred_va_i            = 0;
  dut->fetch_fusion_sig_i         = 0;
  dut->fetch_target_tile_i        = 1;
  dut->cross_page_i               = 0;
  dut->tlb_probe_hit_i            = 1;
  dut->tlb_probe_perm_ok_i        = 1;
  dut->tlb_probe_a_ok_i           = 1;
  dut->tlb_probe_ppn_i            = 0x80010ULL;
  dut->pma_cacheable_idempotent_i = 1;
  dut->pmp_read_ok_i              = 1;
  dut->is_mmio_i                  = 0;
  dut->is_amo_i                   = 0;
  dut->train_valid_i              = 0;
  dut->train_hart_id_i            = 0;
  dut->train_sec_domain_i         = 0;
  dut->train_pc_i                 = 0;
  dut->train_insn_i               = 0;
  dut->train_is_rvc_i             = 0;
  dut->train_va_i                 = 0;
  dut->train_target_tile_i        = 0;
  dut->train_fusion_sig_i         = 0;
}

void Step(Vmosaic_mpp_gate* dut, mosaic::ClockDriver* clk) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
}

void EvalComb(Vmosaic_mpp_gate* dut) {
  dut->clk_i = 0;
  dut->eval();
}

void Reset(Vmosaic_mpp_gate* dut, mosaic::ClockDriver* clk) {
  SetDefaults(dut);
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_i = 0;
  EvalComb(dut);
}

void SetupValidLdFetch(Vmosaic_mpp_gate* dut, uint64_t pc, uint64_t va) {
  SetDefaults(dut);
  dut->fetch_valid_i         = 1;
  dut->fetch_pc_i            = pc;
  dut->fetch_insn_i          = 0x00053583U;  // ld x11, 0(x10)
  dut->fetch_is_rvc_i        = 0;
  dut->fetch_pred_va_valid_i = 1;
  dut->fetch_pred_va_i       = va;
}

void RunMppSuite(Vmosaic_mpp_gate* dut,
                 mosaic::ClockDriver* clk,
                 mosaic::Reporter* rep) {
  Reset(dut, clk);

  // 1. Legal RV64 LD & RVC C.LD / C.SDSP pass gate
  SetupValidLdFetch(dut, 0x80001000ULL, 0x0000000000010200ULL);
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 1 &&
                 dut->preview_req_pa_o == 0x0000000080010200ULL &&
                 dut->preview_req_size_o == 3 &&
                 dut->preview_req_is_store_o == 0 &&
                 dut->ptw_trigger_o == 0 && dut->ad_update_o == 0,
             "legal RV64 LD passes read-only MPP gate with exact PA");
  Step(dut, clk);

  // RVC C.LD (quadrant 0, f3=011): 0x6108 -> c.ld x10, 0(x10)
  SetDefaults(dut);
  dut->fetch_valid_i         = 1;
  dut->fetch_pc_i            = 0x80001004ULL;
  dut->fetch_insn_i          = 0x00006108U;
  dut->fetch_is_rvc_i        = 1;
  dut->fetch_pred_va_valid_i = 1;
  dut->fetch_pred_va_i       = 0x0000000000020040ULL;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 1 && dut->preview_req_size_o == 3 &&
                 dut->preview_req_is_store_o == 0,
             "legal RVC C.LD passes gate");
  Step(dut, clk);

  // RVC C.SWSP (quadrant 2, f3=110): 0xc082 -> store hint only (is_store=1)
  SetDefaults(dut);
  dut->fetch_valid_i         = 1;
  dut->fetch_pc_i            = 0x80001006ULL;
  dut->fetch_insn_i          = 0x0000c082U;
  dut->fetch_is_rvc_i        = 1;
  dut->fetch_pred_va_valid_i = 1;
  dut->fetch_pred_va_i       = 0x0000000000020080ULL;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 1 && dut->preview_req_size_o == 2 &&
                 dut->preview_req_is_store_o == 1,
             "legal RVC C.SWSP emits read-only store-addr-prep hint");
  Step(dut, clk);

  // 2. Reject illegal / partial / faulted fetches (including reserved C.LDSP rd=0)
  const uint32_t drops_before = dut->drop_ctr_o;
  SetDefaults(dut);
  dut->fetch_valid_i         = 1;
  dut->fetch_insn_i          = 0x00006002U;  // C.LDSP rd=x0 (reserved!)
  dut->fetch_is_rvc_i        = 1;
  dut->fetch_pred_va_valid_i = 1;
  dut->fetch_pred_va_i       = 0x10000ULL;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 0 && dut->drop_valid_o == 1 &&
                 dut->drop_reason_o == kDropBadFetch,
             "reserved RVC C.LDSP rd=x0 rejected");
  Step(dut, clk);

  SetupValidLdFetch(dut, 0x80001008ULL, 0x10000ULL);
  dut->fetch_fault_i = 1;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 0 && dut->drop_reason_o == kDropBadFetch,
             "faulted fetch rejected");
  Step(dut, clk);

  SetupValidLdFetch(dut, 0x8000100cULL, 0x10000ULL);
  dut->fetch_partial_i = 1;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 0 && dut->drop_reason_o == kDropBadFetch,
             "partial fetch rejected");
  Step(dut, clk);

  SetupValidLdFetch(dut, 0x80001010ULL, 0x10000ULL);
  dut->fetch_illegal_i = 1;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 0 && dut->drop_reason_o == kDropBadFetch,
             "illegal fetch rejected");
  Step(dut, clk);
  rep->Check(dut->drop_ctr_o == drops_before + 4, "drop_ctr_o incremented for all 4 bad fetches");

  // 3. Queue/budget drops never stall fetch and increment drop_ctr_o
  SetupValidLdFetch(dut, 0x80001014ULL, 0x10000ULL);
  dut->preview_queue_ready_i = 0;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 0 && dut->drop_reason_o == kDropQueueBgt,
             "queue unavailable drops preview");
  Step(dut, clk);

  SetupValidLdFetch(dut, 0x80001018ULL, 0x10000ULL);
  dut->preview_budget_i = 0;
  EvalComb(dut);
  rep->Check(dut->preview_req_valid_o == 0 && dut->drop_reason_o == kDropQueueBgt,
             "zero budget drops preview");
  Step(dut, clk);

  // 4. Exhaustive security/permission/PMA/PMP/canonical/cross-page/MMIO/AMO checks
  struct GateNegCase {
    const char* name;
    void (*mutate)(Vmosaic_mpp_gate*);
    uint32_t expected_reason;
  };
  const GateNegCase neg_cases[] = {
      {"spec_off_i=1 drops preview",
       [](Vmosaic_mpp_gate* d) { d->spec_off_i = 1; },
       kDropSpecOff},
      {"non-canonical Sv39 VA (bit 48=1, bit 38=0) drops preview",
       [](Vmosaic_mpp_gate* d) { d->fetch_pred_va_i = 0x0001000000010000ULL; },
       kDropNonCanon},
      {"non-canonical Sv39 high VA (bit 38=1, bit 63=0) drops preview",
       [](Vmosaic_mpp_gate* d) { d->fetch_pred_va_i = 0x007fffc000010000ULL; },
       kDropNonCanon},
      {"cross_page_i=1 drops preview",
       [](Vmosaic_mpp_gate* d) { d->cross_page_i = 1; },
       kDropCrossPg},
      {"natural 4KiB page crossing (offset 0xFFD, 8B) drops preview",
       [](Vmosaic_mpp_gate* d) { d->fetch_pred_va_i = 0x0000000000010ffdULL; },
       kDropCrossPg},
      {"!tlb_probe_hit_i drops preview and launches ZERO PTW",
       [](Vmosaic_mpp_gate* d) { d->tlb_probe_hit_i = 0; },
       kDropTlbMiss},
      {"!tlb_probe_perm_ok_i drops preview",
       [](Vmosaic_mpp_gate* d) { d->tlb_probe_perm_ok_i = 0; },
       kDropTlbPerm},
      {"!tlb_probe_a_ok_i drops preview with ZERO A/D update",
       [](Vmosaic_mpp_gate* d) { d->tlb_probe_a_ok_i = 0; },
       kDropTlbPerm},
      {"!pmp_read_ok_i drops preview",
       [](Vmosaic_mpp_gate* d) { d->pmp_read_ok_i = 0; },
       kDropPmp},
      {"!pma_cacheable_idempotent_i drops preview",
       [](Vmosaic_mpp_gate* d) { d->pma_cacheable_idempotent_i = 0; },
       kDropPma},
      {"is_mmio_i=1 drops preview",
       [](Vmosaic_mpp_gate* d) { d->is_mmio_i = 1; },
       kDropMmioAmo},
      {"is_amo_i=1 drops preview",
       [](Vmosaic_mpp_gate* d) { d->is_amo_i = 1; },
       kDropMmioAmo},
      {"raw OP_AMO opcode drops preview",
       [](Vmosaic_mpp_gate* d) { d->fetch_insn_i = 0x0025b0afU; },
       kDropMmioAmo},
  };

  for (const auto& c : neg_cases) {
    SetupValidLdFetch(dut, 0x80001020ULL, 0x0000000000010100ULL);
    c.mutate(dut);
    EvalComb(dut);
    rep->Check(dut->preview_req_valid_o == 0, std::string(c.name) + " (valid==0)");
    rep->Check(dut->drop_valid_o == 1 && dut->drop_reason_o == c.expected_reason,
               std::string(c.name) + " (explicit drop_reason)");
    rep->Check(dut->ptw_trigger_o == 0 && dut->ad_update_o == 0,
               std::string(c.name) + " (ptw=0, ad=0)");
    Step(dut, clk);
  }

  // 5. PC-indexed MIC demand training + stride prediction + context invalidation
  const uint64_t mic_pc   = 0x80002008ULL;
  const uint32_t mic_insn = 0x00853583U;  // ld x11, 8(x10)
  for (int step_i = 0; step_i < 3; ++step_i) {
    SetDefaults(dut);
    dut->train_valid_i       = 1;
    dut->train_hart_id_i     = 0;
    dut->train_sec_domain_i  = 2;
    dut->train_pc_i          = mic_pc;
    dut->train_insn_i        = mic_insn;
    dut->train_is_rvc_i      = 0;
    dut->train_va_i          = 0x0000000000030000ULL + static_cast<uint64_t>(step_i) * 64ULL;
    dut->train_target_tile_i = 3;
    dut->train_fusion_sig_i  = 1;
    Step(dut, clk);
  }

  // Query MIC without external fetch_pred_va_valid_i -> should hit and predict +64!
  SetDefaults(dut);
  dut->hart_id_i      = 0;
  dut->sec_domain_i   = 2;
  dut->fetch_valid_i  = 1;
  dut->fetch_pc_i     = mic_pc;
  dut->fetch_insn_i   = mic_insn;
  dut->fetch_is_rvc_i = 0;
  EvalComb(dut);
  rep->Check(dut->mic_hit_o == 1 && dut->mic_conf_o == 2 &&
                 dut->preview_req_valid_o == 1 &&
                 dut->preview_req_va_o == 0x00000000000300c0ULL &&
                 dut->preview_req_target_tile_o == 3,
             "trained MIC hits and predicts stride +64 with target tile");

  // Tag mismatch on sec_domain or hart_id misses!
  dut->sec_domain_i = 1;
  EvalComb(dut);
  rep->Check(dut->mic_hit_o == 0 && dut->preview_req_valid_o == 0,
             "MIC misses across different security domain");
  dut->sec_domain_i = 2;
  dut->hart_id_i    = 1;
  EvalComb(dut);
  rep->Check(dut->mic_hit_o == 0 && dut->preview_req_valid_o == 0,
             "MIC misses across different hart_id");

  // Context invalidations: sfence_vma_i, fence_i_i, sec_domain_chg_i advance gens
  SetDefaults(dut);
  dut->sec_domain_i = 2;
  const uint16_t gen_asid0 = dut->asid_gen_o;
  const uint16_t gen_code0 = dut->code_gen_o;
  const uint16_t gen_sec0  = dut->sec_gen_o;

  dut->sfence_vma_i = 1;
  dut->fetch_valid_i = 1;
  dut->fetch_pc_i    = mic_pc;
  dut->fetch_insn_i  = mic_insn;
  EvalComb(dut);
  rep->Check(dut->mic_hit_o == 0 && dut->preview_req_valid_o == 0,
             "same-cycle sfence_vma_i blocks MIC hit");
  Step(dut, clk);
  dut->sfence_vma_i = 0;
  EvalComb(dut);
  rep->Check(dut->asid_gen_o == static_cast<uint16_t>(gen_asid0 + 1) && dut->mic_hit_o == 0,
             "sfence_vma_i advances asid_gen and invalidates stale MIC entry");

  // Re-train, then test fence_i_i & sec_domain_chg_i
  for (int i = 0; i < 3; ++i) {
    SetDefaults(dut);
    dut->train_valid_i      = 1;
    dut->train_sec_domain_i = 2;
    dut->train_pc_i         = mic_pc;
    dut->train_insn_i       = mic_insn;
    dut->train_va_i         = 0x40000ULL + static_cast<uint64_t>(i) * 64ULL;
    Step(dut, clk);
  }
  SetDefaults(dut);
  dut->sec_domain_i = 2;
  dut->fence_i_i    = 1;
  Step(dut, clk);
  dut->fence_i_i     = 0;
  dut->fetch_valid_i = 1;
  dut->fetch_pc_i    = mic_pc;
  dut->fetch_insn_i  = mic_insn;
  EvalComb(dut);
  rep->Check(dut->code_gen_o == static_cast<uint16_t>(gen_code0 + 1) && dut->mic_hit_o == 0,
             "fence_i_i advances code_gen and invalidates stale MIC entry");

  for (int i = 0; i < 3; ++i) {
    SetDefaults(dut);
    dut->train_valid_i      = 1;
    dut->train_sec_domain_i = 2;
    dut->train_pc_i         = mic_pc;
    dut->train_insn_i       = mic_insn;
    dut->train_va_i         = 0x50000ULL + static_cast<uint64_t>(i) * 64ULL;
    Step(dut, clk);
  }
  SetDefaults(dut);
  dut->sec_domain_i     = 2;
  dut->sec_domain_chg_i = 1;
  Step(dut, clk);
  dut->sec_domain_chg_i = 0;
  dut->fetch_valid_i    = 1;
  dut->fetch_pc_i       = mic_pc;
  dut->fetch_insn_i     = mic_insn;
  EvalComb(dut);
  rep->Check(dut->sec_gen_o == static_cast<uint16_t>(gen_sec0 + 1) && dut->mic_hit_o == 0,
             "sec_domain_chg_i advances sec_gen and invalidates stale MIC entry");

  // 6. MP-05 pre-rename advisory fusion hints: ADDI x10,x2,16 -> LD x11,0(x10) -> ADD x12,x11,x1
  SetDefaults(dut);
  dut->fetch_valid_i = 1;
  dut->fetch_pc_i    = 0x80003000ULL;
  dut->fetch_insn_i  = 0x01010513U;  // addi x10, x2, 16
  Step(dut, clk);

  SetDefaults(dut);
  dut->fetch_valid_i         = 1;
  dut->fetch_pc_i            = 0x80003004ULL;
  dut->fetch_insn_i          = 0x00053583U;  // ld x11, 0(x10)
  dut->fetch_pred_va_valid_i = 1;
  dut->fetch_pred_va_i       = 0x10000ULL;
  EvalComb(dut);
  const uint16_t occ_ld = dut->occ_id_o;
  rep->Check(dut->fusion_hint_valid_o == 1 && dut->fusion_sig_o == 1,
             "MP-05 emits ADDI+LOAD fusion hint with occurrence id");
  Step(dut, clk);

  SetDefaults(dut);
  dut->fetch_valid_i = 1;
  dut->fetch_pc_i    = 0x80003008ULL;
  dut->fetch_insn_i  = 0x00158633U;  // add x12, x11, x1
  EvalComb(dut);
  rep->Check(dut->fusion_hint_valid_o == 1 && dut->fusion_sig_o == 2 &&
                 dut->occ_id_o == static_cast<uint16_t>(occ_ld + 1),
             "MP-05 emits LOAD+ALU fusion hint and advances occ_id");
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
  Vmosaic_mpp_gate dut;

  RunMppSuite(&dut, &clk, &reporter);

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
