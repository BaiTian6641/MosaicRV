// ============================================================================
// tb_shadow_dvr.cpp — Unit testbench for mosaic_shadow_dvr (VX-01 + VX-02)
//
// Exercises:
//   - Strict non-committing architectural isolation (o_arch_wr_en_o == 0,
//     o_store_req_o == 0, o_arch_trap_o == 0) across all operations
//   - Spare-lane lease pool (LANES=4) & bounded Shadow Window (WINDOW_N=32)
//   - Indirect Vector Runahead B[i+N] -> shift/add -> A[B[i+N]] prefetch chain
//     with tag provenance {shadow_id, shadow_gen, lane_lease_gen, context_gen}
//   - Load-only allowlist rejecting OP_STORE, OP_AMO, OP_CSR, unknown store
//     dep, and branches past slice boundary
//   - Poison propagation from unknown snapshot reg, !tlb_probe_hit_i,
//     !tlb_perm_ok_i, is_mmio_i, and pf_rsp_fault_i -> blocks dependent prefetch
//   - Immediate preemption on main_demand_reclaim_i, redirect_i, context_chg_i,
//     and spec_off_i with stale late-response drop and credit drain
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <functional>
#include <string>
#include <vector>

#include "sim_common.h"
#include "Vmosaic_shadow_dvr.h"

namespace {

constexpr uint8_t kOpAdd          = 0;
constexpr uint8_t kOpAddi         = 1;
constexpr uint8_t kOpShl          = 2;
constexpr uint8_t kOpLoadReadonly = 3;
constexpr uint8_t kOpStore        = 4;
constexpr uint8_t kOpAmo          = 5;
constexpr uint8_t kOpCsr          = 6;

struct IssuedPf {
  uint64_t addr;
  uint64_t va;
  uint8_t  shadow_id;
  uint8_t  shadow_gen;
  uint8_t  lease_gen;
  uint8_t  context_gen;
  uint8_t  lane_id;
  uint8_t  slot_id;
};

struct ProbePolicy {
  bool     miss_all  = false;
  bool     mmio_all  = false;
  uint64_t miss_va   = 0;
  bool     has_miss_va = false;
  uint64_t mmio_va   = 0;
  bool     has_mmio_va = false;
  bool     capture_pf = true;
};

struct EnvState {
  ProbePolicy          policy;
  std::vector<IssuedPf> issued;
};

void ClearInputs(Vmosaic_shadow_dvr* dut) {
  dut->spec_off_i              = 0;
  dut->main_demand_reclaim_i   = 0;
  dut->redirect_i              = 0;
  dut->context_chg_i           = 0;
  dut->new_context_gen_i       = 1;
  dut->spare_lane_mask_i       = 0xF;
  dut->lease_req_i             = 0;
  dut->lease_req_lanes_i       = 0xF;
  dut->lease_shadow_id_i       = 0;
  dut->lease_context_gen_i     = 1;
  dut->lease_init_poison_i     = 0xFFFFFFFFU;
  dut->snap_wr_valid_i         = 0;
  dut->snap_wr_idx_i           = 0;
  dut->snap_wr_data_i          = 0;
  dut->snap_wr_poison_i        = 0;
  dut->win_push_i              = 0;
  dut->win_op_i                = 0;
  dut->win_rd_i                = 0;
  dut->win_rs1_i               = 0;
  dut->win_rs2_i               = 0;
  dut->win_use_imm_i           = 0;
  dut->win_imm_i               = 0;
  dut->win_lane_id_i           = 0;
  dut->win_unk_store_dep_i     = 0;
  dut->win_past_branch_bound_i = 0;
  dut->tlb_probe_hit_i         = 0;
  dut->tlb_perm_ok_i           = 0;
  dut->tlb_probe_pa_i          = 0;
  dut->is_mmio_i               = 0;
  dut->pf_req_ready_i          = 1;
  dut->pf_rsp_valid_i          = 0;
  dut->pf_rsp_slot_id_i        = 0;
  dut->pf_rsp_shadow_id_i      = 0;
  dut->pf_rsp_shadow_gen_i     = 0;
  dut->pf_rsp_lease_gen_i      = 0;
  dut->pf_rsp_context_gen_i    = 0;
  dut->pf_rsp_data_i           = 0;
  dut->pf_rsp_fault_i          = 0;
  dut->o_shadow_reg_rd_idx_i   = 0;
}

void CheckIsolationAlways(Vmosaic_shadow_dvr* dut, mosaic::Reporter* rep, const char* where) {
  if (dut->o_arch_wr_en_o != 0) {
    rep->Mismatch(where, "o_arch_wr_en_o == 0", std::to_string(dut->o_arch_wr_en_o));
  }
  rep->Check(dut->o_arch_wr_en_o == 0, std::string(where) + ": no architectural reg write");
  if (dut->o_store_req_o != 0) {
    rep->Mismatch(where, "o_store_req_o == 0", std::to_string(dut->o_store_req_o));
  }
  rep->Check(dut->o_store_req_o == 0, std::string(where) + ": no speculative store");
  rep->Check(dut->o_arch_trap_o == 0, std::string(where) + ": no architectural trap");
}

void ServiceProbe(Vmosaic_shadow_dvr* dut, EnvState* env) {
  if (dut->o_probe_valid_o) {
    const uint64_t va = dut->o_probe_va_o;
    const bool miss = env->policy.miss_all || (env->policy.has_miss_va && va == env->policy.miss_va);
    const bool mmio = env->policy.mmio_all || (env->policy.has_mmio_va && va == env->policy.mmio_va);
    dut->tlb_probe_hit_i = miss ? 0 : 1;
    dut->tlb_perm_ok_i   = miss ? 0 : 1;
    dut->is_mmio_i       = mmio ? 1 : 0;
    dut->tlb_probe_pa_i  = va + 0x10000000ULL;
  } else {
    dut->tlb_probe_hit_i = 0;
    dut->tlb_perm_ok_i   = 0;
    dut->is_mmio_i       = 0;
    dut->tlb_probe_pa_i  = 0;
  }
  dut->eval();
}

void Step(Vmosaic_shadow_dvr* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
          EnvState* env, const char* where) {
  dut->clk_i = 0;
  dut->eval();
  if (!dut->rst_i && env != nullptr) {
    ServiceProbe(dut, env);
    if (env->policy.capture_pf && dut->pf_req_valid_o && dut->pf_req_ready_i) {
      env->issued.push_back({dut->pf_req_addr_o, dut->pf_req_va_o, dut->pf_req_shadow_id_o,
                             dut->pf_req_shadow_gen_o, dut->pf_req_lease_gen_o,
                             dut->pf_req_context_gen_o, dut->pf_req_lane_id_o,
                             dut->pf_req_slot_id_o});
    }
  }
  if (!dut->rst_i) CheckIsolationAlways(dut, rep, where);
  dut->clk_i = 1;
  dut->eval();
  if (!dut->rst_i) CheckIsolationAlways(dut, rep, where);
  clk->Tick();
}

void Reset(Vmosaic_shadow_dvr* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  ClearInputs(dut);
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk, rep, nullptr, "reset");
  }
  dut->rst_i = 0;
  dut->eval();
}

void WriteSnapReg(Vmosaic_shadow_dvr* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
                  EnvState* env, uint8_t idx, uint64_t val, bool poison = false) {
  dut->snap_wr_valid_i  = 1;
  dut->snap_wr_idx_i    = idx;
  dut->snap_wr_data_i   = val;
  dut->snap_wr_poison_i = poison ? 1 : 0;
  Step(dut, clk, rep, env, "snap_wr");
  dut->snap_wr_valid_i  = 0;
}

void PushUop(Vmosaic_shadow_dvr* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
             EnvState* env, uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2,
             bool use_imm, uint64_t imm, uint8_t lane = 0,
             bool unk_store = false, bool past_branch = false) {
  dut->win_push_i              = 1;
  dut->win_op_i                = op;
  dut->win_rd_i                = rd;
  dut->win_rs1_i               = rs1;
  dut->win_rs2_i               = rs2;
  dut->win_use_imm_i           = use_imm ? 1 : 0;
  dut->win_imm_i               = imm;
  dut->win_lane_id_i           = lane;
  dut->win_unk_store_dep_i     = unk_store ? 1 : 0;
  dut->win_past_branch_bound_i = past_branch ? 1 : 0;
  Step(dut, clk, rep, env, "push_uop");
  dut->win_push_i              = 0;
  dut->win_unk_store_dep_i     = 0;
  dut->win_past_branch_bound_i = 0;
}

uint64_t ReadShadowReg(Vmosaic_shadow_dvr* dut, uint8_t idx, bool* poison_out) {
  dut->o_shadow_reg_rd_idx_i = idx;
  dut->eval();
  if (poison_out) *poison_out = (dut->o_shadow_reg_rd_poison_o != 0);
  return dut->o_shadow_reg_rd_val_o;
}

void RunShadowDvrSuite(Vmosaic_shadow_dvr* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep) {
  Reset(dut, clk, rep);
  EnvState env{};

  rep->Check(dut->lease_grant_o == 0, "after reset lease_grant_o is 0");
  rep->Check(dut->lease_drained_o == 1, "after reset lease_drained_o is 1");
  rep->Check(dut->pf_req_valid_o == 0, "after reset pf_req_valid_o is 0");

  // ------------------------------------------------------------------
  // 1. Acquire 4-lane spare lease & load immutable snapshot
  // ------------------------------------------------------------------
  dut->spare_lane_mask_i   = 0xF;
  dut->lease_req_i         = 1;
  dut->lease_req_lanes_i   = 0xF;
  dut->lease_shadow_id_i   = 5;
  dut->lease_context_gen_i = 0x22;
  dut->lease_init_poison_i = 0xFFFFFFFFU;
  Step(dut, clk, rep, &env, "lease_req");
  dut->lease_req_i = 0;

  rep->Check(dut->lease_grant_o == 1, "spare-lane lease granted");
  rep->Check(dut->leased_lanes_o == 0xF, "4 spare lanes leased");
  rep->Check(dut->lease_drained_o == 0, "lease_drained_o is 0 while lease active");

  const uint64_t base_b = 0x80001000ULL;
  const uint64_t base_a = 0x80004000ULL;
  WriteSnapReg(dut, clk, rep, &env, 10, base_b, false);
  WriteSnapReg(dut, clk, rep, &env, 11, base_a, false);
  WriteSnapReg(dut, clk, rep, &env, 12, 0x10ULL, false);
  WriteSnapReg(dut, clk, rep, &env, 25, 0x1234ULL, true);

  // ------------------------------------------------------------------
  // 2. Indirect Vector Runahead B[i+N] -> SHL -> ADD -> A[B[i+N]]
  // ------------------------------------------------------------------
  PushUop(dut, clk, rep, &env, kOpAddi,         13, 10, 0, true, 24, 0);   // x13 = base_B + 24
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 14, 13, 0, true, 0,  0);   // x14 = B[i+3]
  PushUop(dut, clk, rep, &env, kOpShl,          15, 14, 0, true, 3,  0);   // x15 = x14 << 3
  PushUop(dut, clk, rep, &env, kOpAdd,          16, 11, 15, false, 0, 0);  // x16 = base_A + x15
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 17, 16, 0, true, 0,  2);   // lane 2 prefetch A[...]

  for (int cyc = 0; cyc < 4 && env.issued.empty(); ++cyc) {
    Step(dut, clk, rep, &env, "dvr_b_load");
  }

  rep->Check(env.issued.size() == 1, "B[i+N] read-only prefetch issued");
  if (!env.issued.empty()) {
    rep->Check(env.issued[0].va == base_b + 24ULL, "B[i+N] effective VA matches");
    rep->Check(env.issued[0].addr == base_b + 24ULL + 0x10000000ULL,
               "B[i+N] PA matches TLB probe");
    rep->Check(env.issued[0].shadow_id == 5 && env.issued[0].context_gen == 0x22 &&
                   env.issued[0].shadow_gen == dut->shadow_gen_o &&
                   env.issued[0].lease_gen == dut->lane_lease_gen_o &&
                   env.issued[0].lane_id == 0,
               "B[i+N] prefetch carries exact provenance tags");
  }

  // While B[i+N] response has not returned, dependent SHL must stall at head
  Step(dut, clk, rep, &env, "dvr_wait_b");
  rep->Check(dut->o_head_blocked_pending_o == 1, "dependent SHL stalls while B[i+N] is pending");
  rep->Check(dut->pf_req_valid_o == 0, "dependent A[...] prefetch cannot issue before B[i+N]");

  // Return B[i+N] = 42 from IMC into private shadow scratch
  if (!env.issued.empty()) {
    dut->pf_rsp_valid_i       = 1;
    dut->pf_rsp_slot_id_i     = env.issued[0].slot_id;
    dut->pf_rsp_shadow_id_i   = env.issued[0].shadow_id;
    dut->pf_rsp_shadow_gen_i  = env.issued[0].shadow_gen;
    dut->pf_rsp_lease_gen_i   = env.issued[0].lease_gen;
    dut->pf_rsp_context_gen_i = env.issued[0].context_gen;
    dut->pf_rsp_data_i        = 42ULL;
    dut->pf_rsp_fault_i       = 0;
    Step(dut, clk, rep, &env, "dvr_rsp_b");
    dut->pf_rsp_valid_i = 0;
  }

  for (int cyc = 0; cyc < 8 && env.issued.size() < 2; ++cyc) {
    Step(dut, clk, rep, &env, "dvr_a_load");
  }

  rep->Check(env.issued.size() == 2, "indirect A[B[i+N]] prefetch issued after B[i+N] returned");
  if (env.issued.size() >= 2) {
    const uint64_t exp_va = base_a + (42ULL << 3);
    rep->Check(env.issued[1].va == exp_va, "indirect A[...] VA == base_A + (42 << 3)");
    rep->Check(env.issued[1].addr == exp_va + 0x10000000ULL, "indirect A[...] PA matches");
    rep->Check(env.issued[1].lane_id == 2, "indirect A[...] carries spare lane_id=2");
    dut->pf_rsp_valid_i       = 1;
    dut->pf_rsp_slot_id_i     = env.issued[1].slot_id;
    dut->pf_rsp_shadow_id_i   = env.issued[1].shadow_id;
    dut->pf_rsp_shadow_gen_i  = env.issued[1].shadow_gen;
    dut->pf_rsp_lease_gen_i   = env.issued[1].lease_gen;
    dut->pf_rsp_context_gen_i = env.issued[1].context_gen;
    dut->pf_rsp_data_i        = 0xCAFEBABEULL;
    dut->pf_rsp_fault_i       = 0;
    Step(dut, clk, rep, &env, "dvr_rsp_a");
    dut->pf_rsp_valid_i = 0;
  }
  bool x16_poison = true;
  uint64_t x16_val = ReadShadowReg(dut, 16, &x16_poison);
  rep->Check(!x16_poison && x16_val == (base_a + (42ULL << 3)),
             "private shadow scratch x16 holds computed indirect VA");

  // ------------------------------------------------------------------
  // 3. Strict load-only allowlist rejection (STORE, AMO, CSR, unk_store)
  // ------------------------------------------------------------------
  const uint32_t rej_before = dut->o_rejected_op_ctr_o;
  const uint32_t pf_before_rej = dut->o_pf_issued_ctr_o;
  PushUop(dut, clk, rep, &env, kOpStore, 0, 10, 12, true, 0, 0);
  PushUop(dut, clk, rep, &env, kOpAmo,   18, 10, 12, false, 0, 0);
  PushUop(dut, clk, rep, &env, kOpCsr,   19, 10, 0, true, 0, 0);
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 20, 10, 0, true, 8, 0, true /*unk_store*/);
  for (int cyc = 0; cyc < 4; ++cyc) {
    Step(dut, clk, rep, &env, "allowlist_reject");
  }
  rep->Check(dut->o_pf_issued_ctr_o == pf_before_rej,
             "disallowed ops / unknown store dep emit no prefetch");
  rep->Check(dut->o_rejected_op_ctr_o == rej_before + 4,
             "rejected_op_ctr incremented for STORE, AMO, CSR, unknown_store_dep");
  bool x20_poison = false;
  (void)ReadShadowReg(dut, 20, &x20_poison);
  rep->Check(x20_poison, "unknown store dep marks destination x20 poisoned");

  // ------------------------------------------------------------------
  // 4. Poison propagation: unknown source, !tlb_probe_hit_i, is_mmio_i, fault
  // ------------------------------------------------------------------
  const uint32_t pf_before_poison = dut->o_pf_issued_ctr_o;
  // 4a. Unknown snapshot reg x25 (poison=1) -> ADDI x26 -> SHL x27 -> LOAD x28
  PushUop(dut, clk, rep, &env, kOpAddi,         26, 25, 0, true, 8, 0);
  PushUop(dut, clk, rep, &env, kOpShl,          27, 26, 0, true, 3, 0);
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 28, 27, 0, true, 0, 0);
  for (int cyc = 0; cyc < 4; ++cyc) {
    Step(dut, clk, rep, &env, "poison_unknown_src");
  }
  bool x26_p = false, x27_p = false, x28_p = false;
  (void)ReadShadowReg(dut, 26, &x26_p);
  (void)ReadShadowReg(dut, 27, &x27_p);
  (void)ReadShadowReg(dut, 28, &x28_p);
  rep->Check(x26_p && x27_p && x28_p, "poison propagates through ADDI -> SHL -> LOAD_READONLY");

  // 4b. Failed TLB probe (!tlb_probe_hit_i) poisons dest & blocks indirect A[...]
  env.policy.has_miss_va = true;
  env.policy.miss_va     = base_b + 32ULL;
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 21, 10, 0, true, 32, 0);
  PushUop(dut, clk, rep, &env, kOpAdd,          22, 11, 21, false, 0, 0);
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 23, 22, 0, true, 0, 0);
  for (int cyc = 0; cyc < 5; ++cyc) {
    Step(dut, clk, rep, &env, "poison_tlb_miss");
  }
  env.policy.has_miss_va = false;
  bool x21_p = false, x23_p = false;
  (void)ReadShadowReg(dut, 21, &x21_p);
  (void)ReadShadowReg(dut, 23, &x23_p);
  rep->Check(x21_p && x23_p, "failed TLB probe marks x21 and dependent x23 poisoned");

  // 4c. MMIO (is_mmio_i=1) poisons dest & blocks dependent load
  env.policy.has_mmio_va = true;
  env.policy.mmio_va     = base_b + 40ULL;
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 21, 10, 0, true, 40, 0);
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 23, 21, 0, true, 0, 0);
  for (int cyc = 0; cyc < 4; ++cyc) {
    Step(dut, clk, rep, &env, "poison_mmio");
  }
  env.policy.has_mmio_va = false;
  rep->Check(dut->o_pf_issued_ctr_o == pf_before_poison,
             "zero prefetches emitted across all poisoned/TLB-miss/MMIO chains");

  // 4d. Response fault on B[i+N] marks dest poisoned & blocks dependent A[...]
  const size_t before_fault_cnt = env.issued.size();
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 24, 10, 0, true, 48, 0);
  PushUop(dut, clk, rep, &env, kOpAddi,         29, 24, 0, true, 16, 0);
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 30, 29, 0, true, 0,  0);
  for (int cyc = 0; cyc < 4 && env.issued.size() == before_fault_cnt; ++cyc) {
    Step(dut, clk, rep, &env, "issue_before_fault");
  }
  rep->Check(env.issued.size() == before_fault_cnt + 1, "fault test B load issued");
  if (env.issued.size() > before_fault_cnt) {
    const auto& pf = env.issued.back();
    dut->pf_rsp_valid_i       = 1;
    dut->pf_rsp_slot_id_i     = pf.slot_id;
    dut->pf_rsp_shadow_id_i   = pf.shadow_id;
    dut->pf_rsp_shadow_gen_i  = pf.shadow_gen;
    dut->pf_rsp_lease_gen_i   = pf.lease_gen;
    dut->pf_rsp_context_gen_i = pf.context_gen;
    dut->pf_rsp_data_i        = 0xBADBADULL;
    dut->pf_rsp_fault_i       = 1;
    Step(dut, clk, rep, &env, "fault_rsp");
    dut->pf_rsp_valid_i = 0;
  }

  const uint32_t pf_before_dep_after_fault = dut->o_pf_issued_ctr_o;
  for (int cyc = 0; cyc < 5; ++cyc) {
    Step(dut, clk, rep, &env, "after_fault_drain");
  }
  rep->Check(dut->o_pf_issued_ctr_o == pf_before_dep_after_fault,
             "pf_issued_ctr unchanged after faulted B load");
  bool x24_p = false, x30_p = false;
  (void)ReadShadowReg(dut, 24, &x24_p);
  (void)ReadShadowReg(dut, 30, &x30_p);
  rep->Check(x24_p && x30_p, "response fault marks x24 and dependent x30 poisoned");

  // ------------------------------------------------------------------
  // 5. Branch past slice boundary halts slice
  // ------------------------------------------------------------------
  PushUop(dut, clk, rep, &env, kOpAddi, 3, 10, 0, true, 4, 0, false, true /*past_branch*/);
  for (int cyc = 0; cyc < 3; ++cyc) Step(dut, clk, rep, &env, "branch_bound");
  rep->Check(dut->win_ready_o == 0, "branch past slice boundary halts shadow window");

  // ------------------------------------------------------------------
  // 6. Preemption (redirect_i, main_demand_reclaim_i, context_chg_i, spec_off_i)
  //    & Stale late response absorption + credit drain
  // ------------------------------------------------------------------
  dut->redirect_i = 1;
  Step(dut, clk, rep, &env, "redirect_clear");
  dut->redirect_i = 0;
  rep->Check(dut->lease_grant_o == 0 && dut->lease_drained_o == 1,
             "idle lease preempts cleanly");

  dut->lease_req_i         = 1;
  dut->lease_req_lanes_i   = 0xF;
  dut->lease_shadow_id_i   = 6;
  dut->lease_context_gen_i = 0x33;
  dut->lease_init_poison_i = 0xFFFFFFFFU;
  Step(dut, clk, rep, &env, "lease_req_2");
  dut->lease_req_i = 0;
  WriteSnapReg(dut, clk, rep, &env, 10, base_b, false);

  const size_t idx_preempt_start = env.issued.size();
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 4, 10, 0, true, 0x100, 0);
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 5, 10, 0, true, 0x200, 1);
  for (int cyc = 0; cyc < 4 && env.issued.size() < idx_preempt_start + 2; ++cyc) {
    Step(dut, clk, rep, &env, "issue_2_inflight");
  }
  rep->Check(env.issued.size() == idx_preempt_start + 2 && dut->o_pending_credits_o == 2,
             "2 prefetches in flight with 2 pending credits");

  // Push a 3rd load, then immediately assert main_demand_reclaim_i
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 6, 10, 0, true, 0x300, 0);
  const uint8_t sgen_before = dut->shadow_gen_o;
  dut->main_demand_reclaim_i = 1;
  ServiceProbe(dut, &env);
  rep->Check(dut->pf_req_valid_o == 0,
             "pf_req_valid_o drops combinationally on main_demand_reclaim_i");
  Step(dut, clk, rep, nullptr, "preempt_reclaim");
  dut->main_demand_reclaim_i = 0;

  rep->Check(dut->lease_grant_o == 0, "lease revoked immediately on reclaim");
  rep->Check(dut->shadow_gen_o == static_cast<uint8_t>(sgen_before + 1),
             "shadow_gen advances on preemption");
  rep->Check(dut->lease_drained_o == 0 && dut->o_pending_credits_o == 2,
             "lease_drained_o waits while 2 credits remain pending");

  // Return the 2 stale responses -> must be dropped & drain credits
  const uint32_t stale_before = dut->o_stale_drop_ctr_o;
  for (size_t i = idx_preempt_start; i < env.issued.size(); ++i) {
    const auto& pf = env.issued[i];
    dut->pf_rsp_valid_i       = 1;
    dut->pf_rsp_slot_id_i     = pf.slot_id;
    dut->pf_rsp_shadow_id_i   = pf.shadow_id;
    dut->pf_rsp_shadow_gen_i  = pf.shadow_gen;
    dut->pf_rsp_lease_gen_i   = pf.lease_gen;
    dut->pf_rsp_context_gen_i = pf.context_gen;
    dut->pf_rsp_data_i        = 0xDEADBEEFULL;
    dut->pf_rsp_fault_i       = 0;
    Step(dut, clk, rep, &env, "stale_drain");
  }
  dut->pf_rsp_valid_i = 0;
  rep->Check(dut->o_stale_drop_ctr_o == stale_before + 2,
             "stale late responses dropped and counted");
  rep->Check(dut->o_pending_credits_o == 0 && dut->lease_drained_o == 1,
             "lease_drained_o asserts once all pending credits return");
  bool x4_p = false;
  uint64_t x4_val = ReadShadowReg(dut, 4, &x4_p);
  rep->Check(x4_val != 0xDEADBEEFULL, "stale response never overwrites shadow scratch");

  // ------------------------------------------------------------------
  // 7. spec_off_i & context_chg_i preemption checks + WINDOW_N=32 full bound
  // ------------------------------------------------------------------
  dut->lease_req_i         = 1;
  dut->lease_req_lanes_i   = 0xF;
  dut->lease_shadow_id_i   = 7;
  dut->lease_context_gen_i = 0x44;
  dut->lease_init_poison_i = 0xFFFFFFFFU;
  Step(dut, clk, rep, &env, "lease_req_3");
  dut->lease_req_i = 0;
  WriteSnapReg(dut, clk, rep, &env, 10, base_b, false);

  const size_t idx_w32 = env.issued.size();
  PushUop(dut, clk, rep, &env, kOpLoadReadonly, 7, 10, 0, true, 0, 0);
  Step(dut, clk, rep, &env, "head_pending_load");
  rep->Check(env.issued.size() == idx_w32 + 1, "head load issued before WINDOW_N=32 fill");

  // Push 32 ops dependent on pending x7 so all 32 sit in the window
  for (int k = 0; k < 32; ++k) {
    PushUop(dut, clk, rep, &env, kOpAddi, 8, 7, 0, true, k, 0);
  }
  rep->Check(dut->o_win_count_o == 32 && dut->win_ready_o == 0,
             "bounded WINDOW_N=32 stops admission at 32 entries without blocking main");

  // Preempt via context_chg_i + spec_off_i
  dut->context_chg_i     = 1;
  dut->new_context_gen_i = 0x55;
  dut->spec_off_i        = 1;
  Step(dut, clk, rep, nullptr, "context_and_spec_off");
  dut->context_chg_i = 0;
  dut->spec_off_i    = 0;
  rep->Check(dut->context_gen_o == 0x55 && dut->lease_grant_o == 0,
             "context_chg_i & spec_off_i preempt immediately and update context_gen");

  if (env.issued.size() > idx_w32) {
    const auto& pf = env.issued[idx_w32];
    dut->pf_rsp_valid_i       = 1;
    dut->pf_rsp_slot_id_i     = pf.slot_id;
    dut->pf_rsp_shadow_id_i   = pf.shadow_id;
    dut->pf_rsp_shadow_gen_i  = pf.shadow_gen;
    dut->pf_rsp_lease_gen_i   = pf.lease_gen;
    dut->pf_rsp_context_gen_i = pf.context_gen;
    dut->pf_rsp_data_i        = 0;
    dut->pf_rsp_fault_i       = 0;
    Step(dut, clk, rep, &env, "final_drain");
    dut->pf_rsp_valid_i = 0;
  }
  rep->Check(dut->lease_drained_o == 1, "final drain completes cleanly");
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
  Vmosaic_shadow_dvr dut;

  RunShadowDvrSuite(&dut, &clk, &reporter);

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
