// ============================================================================
// tb_dataflow_fusion.cpp — EF-05 + EF-06: Two-Pass Dynamic Dataflow Fusion &
// Non-Atomic Compound Memory Forms Unit Testbench
//
// Exercises `mosaic_dataflow_fusion`:
//   - Pass A (pre-rename): matches all 6 forms (`SHIFT_ADD`, `ALU_CHAIN`,
//     `AGU_LOAD`, `LOAD_ALU`, `ALU_STORE`, `LOAD_MODIFY_STORE`), rejects
//     `is_mmio`, `is_amo`, `is_csr`, `is_fence`, `is_branch`, `is_illegal`, and
//     `arch_rd == 0`
//   - Pass B (post-rename): physical `{prf_tag, prf_gen}` RAW check, WAW/WAR/
//     branch/fence hazard rejection, observable intermediate-value preservation
//     (`ext_consumer_i` / `irq_boundary_i` / `debug_step_i` -> `midval_preserved_o`)
//   - Per-member ROB/PC/LQ/SQ identity preservation, independent `instret_inc_o[m]`
//   - Oldest-fault priority
//   - Mid-packet split-kill (younger killed without squashing surviving older)
//   - Strictly non-atomic `LOAD_MODIFY_STORE` (`sq_commit_auth_o` ONLY when store
//     member at ROB head & no prior fault; `is_amo_o == 0` always)
//   - Full `PKT_SLOTS=8` table pressure & generation-checked completion
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_dataflow_fusion.h"

namespace {

constexpr uint8_t kFuseNone = 0;
constexpr uint8_t kFuseShiftAdd = 1;
constexpr uint8_t kFuseAluChain = 2;
constexpr uint8_t kFuseAguLoad = 3;
constexpr uint8_t kFuseLoadAlu = 4;
constexpr uint8_t kFuseAluStore = 5;
constexpr uint8_t kFuseLoadModifyStore = 6;

constexpr uint8_t kOpkOther = 0;
constexpr uint8_t kOpkShift = 1;
constexpr uint8_t kOpkAdd = 2;
constexpr uint8_t kOpkAlu = 3;
constexpr uint8_t kOpkLoad = 4;
constexpr uint8_t kOpkStore = 5;

struct MemberSpec {
  bool valid = false;
  uint8_t op_kind = kOpkOther;
  uint8_t rs1 = 0;
  uint8_t rs2 = 0;
  uint8_t rd = 0;
  bool uses_rs1 = false;
  bool uses_rs2 = false;
  bool writes_rd = false;
  bool is_mmio = false;
  bool is_amo = false;
  bool is_csr = false;
  bool is_fence = false;
  bool is_branch = false;
  bool is_illegal = false;

  uint8_t prd_tag = 0;
  uint8_t prd_gen = 0;
  uint8_t prs1_tag = 0;
  uint8_t prs1_gen = 0;
  uint8_t prs2_tag = 0;
  uint8_t prs2_gen = 0;

  uint8_t rob_idx = 0;
  uint8_t rob_gen = 0;
  uint64_t pc = 0;
  uint8_t lq_id = 0;
  uint8_t sq_id = 0;
};

void Step(Vmosaic_dataflow_fusion* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void ClearInputs(Vmosaic_dataflow_fusion* dut) {
  dut->flush_i = 0;
  dut->pa_valid_i = 0;
  dut->pa_op_kind_i = 0;
  dut->pa_arch_rs1_i = 0;
  dut->pa_arch_rs2_i = 0;
  dut->pa_arch_rd_i = 0;
  dut->pa_uses_rs1_i = 0;
  dut->pa_uses_rs2_i = 0;
  dut->pa_writes_rd_i = 0;
  dut->pa_is_mmio_i = 0;
  dut->pa_is_amo_i = 0;
  dut->pa_is_csr_i = 0;
  dut->pa_is_fence_i = 0;
  dut->pa_is_branch_i = 0;
  dut->pa_is_illegal_i = 0;

  dut->pb_alloc_req_i = 0;
  dut->pb_prd_tag_i = 0;
  dut->pb_prd_gen_i = 0;
  dut->pb_prs1_tag_i = 0;
  dut->pb_prs1_gen_i = 0;
  dut->pb_prs2_tag_i = 0;
  dut->pb_prs2_gen_i = 0;
  dut->pb_intervening_waw_i = 0;
  dut->pb_intervening_war_i = 0;
  dut->pb_intervening_br_fence_i = 0;
  dut->pb_tile_cap_ok_i = 1;
  dut->ext_consumer_i = 0;
  dut->irq_boundary_i = 0;
  dut->debug_step_i = 0;
  dut->pb_rob_idx_i = 0;
  dut->pb_rob_gen_i = 0;
  for (int w = 0; w < 6; ++w) {
    dut->pb_pc_i[w] = 0;
  }
  dut->pb_lq_id_i = 0;
  dut->pb_sq_id_i = 0;

  dut->comp_valid_i = 0;
  dut->comp_pkt_id_i = 0;
  dut->comp_pkt_gen_i = 0;
  dut->comp_member_idx_i = 0;
  dut->comp_fault_i = 0;
  dut->comp_cause_i = 0;
  dut->comp_result_i = 0;

  dut->split_kill_valid_i = 0;
  dut->split_kill_pkt_id_i = 0;
  dut->split_kill_pkt_gen_i = 0;
  dut->split_kill_from_member_i = 0;

  dut->ret_query_valid_i = 0;
  dut->ret_pkt_id_i = 0;
  dut->ret_rob_is_head_i = 0;
  dut->ret_commit_en_i = 0;

  dut->dbg_slot_i = 0;
}

void Reset(Vmosaic_dataflow_fusion* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  ClearInputs(dut);
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n = 1;
  Step(dut, clk);
}

void DriveMembers(Vmosaic_dataflow_fusion* dut, const MemberSpec m[3]) {
  uint32_t valid = 0;
  uint32_t opk = 0;
  uint32_t rs1 = 0;
  uint32_t rs2 = 0;
  uint32_t rd = 0;
  uint32_t u_rs1 = 0;
  uint32_t u_rs2 = 0;
  uint32_t w_rd = 0;
  uint32_t mmio = 0;
  uint32_t amo = 0;
  uint32_t csr = 0;
  uint32_t fence = 0;
  uint32_t branch = 0;
  uint32_t ill = 0;

  uint32_t prd_tag = 0;
  uint32_t prd_gen = 0;
  uint32_t prs1_tag = 0;
  uint32_t prs1_gen = 0;
  uint32_t prs2_tag = 0;
  uint32_t prs2_gen = 0;
  uint32_t rob_idx = 0;
  uint32_t rob_gen = 0;
  uint32_t lq_id = 0;
  uint32_t sq_id = 0;

  for (int w = 0; w < 6; ++w) {
    dut->pb_pc_i[w] = 0;
  }

  for (int i = 0; i < 3; ++i) {
    if (m[i].valid) valid |= (1U << i);
    opk |= (static_cast<uint32_t>(m[i].op_kind & 0x7) << (i * 3));
    rs1 |= (static_cast<uint32_t>(m[i].rs1 & 0x1F) << (i * 5));
    rs2 |= (static_cast<uint32_t>(m[i].rs2 & 0x1F) << (i * 5));
    rd |= (static_cast<uint32_t>(m[i].rd & 0x1F) << (i * 5));
    if (m[i].uses_rs1) u_rs1 |= (1U << i);
    if (m[i].uses_rs2) u_rs2 |= (1U << i);
    if (m[i].writes_rd) w_rd |= (1U << i);
    if (m[i].is_mmio) mmio |= (1U << i);
    if (m[i].is_amo) amo |= (1U << i);
    if (m[i].is_csr) csr |= (1U << i);
    if (m[i].is_fence) fence |= (1U << i);
    if (m[i].is_branch) branch |= (1U << i);
    if (m[i].is_illegal) ill |= (1U << i);

    prd_tag |= (static_cast<uint32_t>(m[i].prd_tag & 0x7F) << (i * 7));
    prd_gen |= (static_cast<uint32_t>(m[i].prd_gen & 0xFF) << (i * 8));
    prs1_tag |= (static_cast<uint32_t>(m[i].prs1_tag & 0x7F) << (i * 7));
    prs1_gen |= (static_cast<uint32_t>(m[i].prs1_gen & 0xFF) << (i * 8));
    prs2_tag |= (static_cast<uint32_t>(m[i].prs2_tag & 0x7F) << (i * 7));
    prs2_gen |= (static_cast<uint32_t>(m[i].prs2_gen & 0xFF) << (i * 8));

    rob_idx |= (static_cast<uint32_t>(m[i].rob_idx & 0x3F) << (i * 6));
    rob_gen |= (static_cast<uint32_t>(m[i].rob_gen & 0x7F) << (i * 7));
    lq_id |= (static_cast<uint32_t>(m[i].lq_id & 0x7) << (i * 3));
    sq_id |= (static_cast<uint32_t>(m[i].sq_id & 0x7) << (i * 3));

    dut->pb_pc_i[i * 2] = static_cast<uint32_t>(m[i].pc & 0xFFFFFFFFULL);
    dut->pb_pc_i[i * 2 + 1] = static_cast<uint32_t>(m[i].pc >> 32);
  }

  dut->pa_valid_i = valid;
  dut->pa_op_kind_i = opk;
  dut->pa_arch_rs1_i = rs1;
  dut->pa_arch_rs2_i = rs2;
  dut->pa_arch_rd_i = rd;
  dut->pa_uses_rs1_i = u_rs1;
  dut->pa_uses_rs2_i = u_rs2;
  dut->pa_writes_rd_i = w_rd;
  dut->pa_is_mmio_i = mmio;
  dut->pa_is_amo_i = amo;
  dut->pa_is_csr_i = csr;
  dut->pa_is_fence_i = fence;
  dut->pa_is_branch_i = branch;
  dut->pa_is_illegal_i = ill;

  dut->pb_prd_tag_i = prd_tag;
  dut->pb_prd_gen_i = prd_gen;
  dut->pb_prs1_tag_i = prs1_tag;
  dut->pb_prs1_gen_i = prs1_gen;
  dut->pb_prs2_tag_i = prs2_tag;
  dut->pb_prs2_gen_i = prs2_gen;
  dut->pb_rob_idx_i = rob_idx;
  dut->pb_rob_gen_i = rob_gen;
  dut->pb_lq_id_i = lq_id;
  dut->pb_sq_id_i = sq_id;
}

void ExpectCheck(mosaic::Reporter* rep, bool cond, const std::string& where,
                 const std::string& exp, const std::string& act) {
  if (!cond) {
    rep->Mismatch(where, exp, act);
  }
  rep->Check(cond, where + ": " + exp);
}

MemberSpec MakeShiftAdd(MemberSpec m[3]) {
  m[0] = {true, kOpkShift, 10, 0, 5, true, false, true, false, false, false, false, false, false,
          32, 1, 10, 1, 0, 0, 4, 1, 0x80001000ULL, 0, 0};
  m[1] = {true, kOpkAdd, 5, 11, 6, true, true, true, false, false, false, false, false, false,
          33, 1, 32, 1, 11, 1, 5, 1, 0x80001004ULL, 0, 0};
  m[2] = {};
  return m[0];
}

void MakeAluChain3(MemberSpec m[3], uint8_t rob_base) {
  m[0] = {true, kOpkAlu, 10, 11, 5, true, true, true, false, false, false, false, false, false,
          40, 2, 10, 1, 11, 1, rob_base, 1, 0x80002000ULL, 0, 0};
  m[1] = {true, kOpkAdd, 5, 12, 6, true, true, true, false, false, false, false, false, false,
          41, 2, 40, 2, 12, 1, static_cast<uint8_t>(rob_base + 1), 1, 0x80002004ULL, 0, 0};
  m[2] = {true, kOpkAlu, 6, 13, 7, true, true, true, false, false, false, false, false, false,
          42, 2, 41, 2, 13, 1, static_cast<uint8_t>(rob_base + 2), 1, 0x80002008ULL, 0, 0};
}

void MakeLoadModifyStore(MemberSpec m[3], uint8_t rob_base, uint8_t lq, uint8_t sq) {
  m[0] = {true, kOpkLoad, 10, 0, 5, true, false, true, false, false, false, false, false, false,
          50, 3, 10, 1, 0, 0, rob_base, 1, 0x80003000ULL, lq, 0};
  m[1] = {true, kOpkAdd, 5, 0, 5, true, false, true, false, false, false, false, false, false,
          51, 3, 50, 3, 0, 0, static_cast<uint8_t>(rob_base + 1), 1, 0x80003004ULL, 0, 0};
  m[2] = {true, kOpkStore, 10, 5, 0, true, true, false, false, false, false, false, false, false,
          0, 0, 10, 1, 51, 3, static_cast<uint8_t>(rob_base + 2), 1, 0x80003008ULL, 0, sq};
}

void RunSuite(Vmosaic_dataflow_fusion* dut, mosaic::ClockDriver* clk,
              mosaic::Reporter* rep) {
  Reset(dut, clk);
  ExpectCheck(rep, dut->o_live_pkts_o == 0 && dut->is_amo_o == 0,
              "reset", "live_pkts=0, is_amo=0",
              "live=" + std::to_string(dut->o_live_pkts_o));

  // 1. Pass A: verify all 6 forms match
  MemberSpec m[3];

  // 1a. FUSE_SHIFT_ADD
  MakeShiftAdd(m);
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep,
              dut->pa_cand_valid_o == 1 && dut->pa_cand_form_o == kFuseShiftAdd &&
                  dut->pa_cand_len_o == 2 && dut->pb_verify_ok_o == 1,
              "pa_shift_add", "FUSE_SHIFT_ADD len=2",
              "valid=" + std::to_string(dut->pa_cand_valid_o) +
                  " form=" + std::to_string(dut->pa_cand_form_o));

  // 1b. FUSE_ALU_CHAIN (3-op)
  MakeAluChain3(m, 10);
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep,
              dut->pa_cand_valid_o == 1 && dut->pa_cand_form_o == kFuseAluChain &&
                  dut->pa_cand_len_o == 3 && dut->pb_verify_ok_o == 1,
              "pa_alu_chain_3", "FUSE_ALU_CHAIN len=3",
              "form=" + std::to_string(dut->pa_cand_form_o) +
                  " len=" + std::to_string(dut->pa_cand_len_o));

  // 1c. FUSE_AGU_LOAD
  m[0] = {true, kOpkAdd, 10, 0, 5, true, false, true, false, false, false, false, false, false,
          60, 1, 10, 1, 0, 0, 1, 1, 0x80001100ULL, 0, 0};
  m[1] = {true, kOpkLoad, 5, 0, 6, true, false, true, false, false, false, false, false, false,
          61, 1, 60, 1, 0, 0, 2, 1, 0x80001104ULL, 1, 0};
  m[2] = {};
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep,
              dut->pa_cand_valid_o == 1 && dut->pa_cand_form_o == kFuseAguLoad &&
                  dut->pa_cand_len_o == 2 && dut->pb_verify_ok_o == 1,
              "pa_agu_load", "FUSE_AGU_LOAD len=2",
              "form=" + std::to_string(dut->pa_cand_form_o));

  // 1d. FUSE_LOAD_ALU
  m[0] = {true, kOpkLoad, 10, 0, 5, true, false, true, false, false, false, false, false, false,
          62, 1, 10, 1, 0, 0, 1, 1, 0x80001200ULL, 2, 0};
  m[1] = {true, kOpkAlu, 5, 11, 6, true, true, true, false, false, false, false, false, false,
          63, 1, 62, 1, 11, 1, 2, 1, 0x80001204ULL, 0, 0};
  m[2] = {};
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep,
              dut->pa_cand_valid_o == 1 && dut->pa_cand_form_o == kFuseLoadAlu &&
                  dut->pa_cand_len_o == 2 && dut->pb_verify_ok_o == 1,
              "pa_load_alu", "FUSE_LOAD_ALU len=2",
              "form=" + std::to_string(dut->pa_cand_form_o));

  // 1e. FUSE_ALU_STORE
  m[0] = {true, kOpkAlu, 10, 11, 5, true, true, true, false, false, false, false, false, false,
          64, 1, 10, 1, 11, 1, 1, 1, 0x80001300ULL, 0, 0};
  m[1] = {true, kOpkStore, 12, 5, 0, true, true, false, false, false, false, false, false, false,
          0, 0, 12, 1, 64, 1, 2, 1, 0x80001304ULL, 0, 3};
  m[2] = {};
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep,
              dut->pa_cand_valid_o == 1 && dut->pa_cand_form_o == kFuseAluStore &&
                  dut->pa_cand_len_o == 2 && dut->pb_verify_ok_o == 1,
              "pa_alu_store", "FUSE_ALU_STORE len=2",
              "form=" + std::to_string(dut->pa_cand_form_o));

  // 1f. FUSE_LOAD_MODIFY_STORE (MUST keep is_amo_o == 0!)
  MakeLoadModifyStore(m, 30, 2, 5);
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep,
              dut->pa_cand_valid_o == 1 &&
                  dut->pa_cand_form_o == kFuseLoadModifyStore &&
                  dut->pa_cand_len_o == 3 && dut->pb_verify_ok_o == 1 &&
                  dut->is_amo_o == 0,
              "pa_load_modify_store",
              "FUSE_LOAD_MODIFY_STORE len=3 with is_amo_o=0",
              "form=" + std::to_string(dut->pa_cand_form_o) +
                  " is_amo=" + std::to_string(dut->is_amo_o));

  // 2. Pass A rejections (mmio, amo, csr, fence, branch, illegal, arch_rd==0)
  for (int rej = 0; rej < 7; ++rej) {
    MakeShiftAdd(m);
    if (rej == 0) m[0].is_mmio = true;
    if (rej == 1) m[1].is_amo = true;
    if (rej == 2) m[0].is_csr = true;
    if (rej == 3) m[1].is_fence = true;
    if (rej == 4) m[1].is_branch = true;
    if (rej == 5) m[0].is_illegal = true;
    if (rej == 6) m[0].rd = 0;  // arch_rd == 0
    DriveMembers(dut, m);
    dut->eval();
    ExpectCheck(rep, dut->pa_cand_valid_o == 0 && dut->pa_cand_form_o == kFuseNone,
                "pa_reject_" + std::to_string(rej),
                "forbidden op / x0 rejected with FUSE_NONE",
                "valid=" + std::to_string(dut->pa_cand_valid_o) +
                    " form=" + std::to_string(dut->pa_cand_form_o));
  }

  // Also reject arch_rd == 0 on consumer ALU op
  MakeShiftAdd(m);
  m[1].rd = 0;
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep, dut->pa_cand_valid_o == 0, "pa_reject_consumer_rd0",
              "consumer arch_rd=0 rejected",
              "valid=" + std::to_string(dut->pa_cand_valid_o));

  // 3. Pass B rejections (phys gen mismatch, WAW, WAR, br/fence, !cap, dup ROB)
  MakeShiftAdd(m);
  m[1].prs1_gen = 9;  // mismatches m[0].prd_gen (1)
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep, dut->pa_cand_valid_o == 1 && dut->pb_verify_ok_o == 0,
              "pb_reject_phys_gen_mismatch",
              "Pass B rejects physical prf_gen mismatch",
              "pb_ok=" + std::to_string(dut->pb_verify_ok_o));

  MakeShiftAdd(m);
  DriveMembers(dut, m);
  dut->pb_intervening_waw_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->pb_verify_ok_o == 0, "pb_reject_waw",
              "Pass B rejects intervening WAW", "pb_ok=1");
  dut->pb_intervening_waw_i = 0;

  dut->pb_intervening_war_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->pb_verify_ok_o == 0, "pb_reject_war",
              "Pass B rejects intervening WAR", "pb_ok=1");
  dut->pb_intervening_war_i = 0;

  dut->pb_intervening_br_fence_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->pb_verify_ok_o == 0, "pb_reject_br_fence",
              "Pass B rejects intervening branch/fence", "pb_ok=1");
  dut->pb_intervening_br_fence_i = 0;

  dut->pb_tile_cap_ok_i = 0;
  dut->eval();
  ExpectCheck(rep, dut->pb_verify_ok_o == 0, "pb_reject_cap",
              "Pass B rejects !tile_cap_ok_i", "pb_ok=1");
  dut->pb_tile_cap_ok_i = 1;

  // Duplicate ROB index rejected at Pass B
  MakeShiftAdd(m);
  m[1].rob_idx = m[0].rob_idx;
  DriveMembers(dut, m);
  dut->eval();
  ExpectCheck(rep, dut->pb_verify_ok_o == 0, "pb_reject_dup_rob",
              "Pass B rejects duplicate rob_idx", "pb_ok=1");

  // 4. Observable intermediate value preservation (`ext_consumer_i`, `irq_boundary_i`, `debug_step_i`)
  MakeShiftAdd(m);
  DriveMembers(dut, m);
  dut->ext_consumer_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->midval_preserved_o == 1, "midval_ext_consumer",
              "midval_preserved_o=1 for ext_consumer_i",
              "midval=" + std::to_string(dut->midval_preserved_o));
  dut->ext_consumer_i = 0;

  dut->irq_boundary_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->midval_preserved_o == 1, "midval_irq_boundary",
              "midval_preserved_o=1 for irq_boundary_i",
              "midval=" + std::to_string(dut->midval_preserved_o));
  dut->irq_boundary_i = 0;

  dut->debug_step_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->midval_preserved_o == 1, "midval_debug_step",
              "midval_preserved_o=1 for debug_step_i",
              "midval=" + std::to_string(dut->midval_preserved_o));
  dut->debug_step_i = 0;

  // 5. Packet allocation, distinct ROB indices, out-of-order completion,
  //    in-order independent instret_inc_o[m], and preserved midval output
  MakeAluChain3(m, 10);
  DriveMembers(dut, m);
  dut->ext_consumer_i = 1;
  dut->pb_alloc_req_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->pb_alloc_ok_o == 1, "alloc_alu3_ok",
              "pb_alloc_ok_o=1", "ok=0");
  const uint8_t pkt0_id = dut->pb_alloc_pkt_id_o;
  const uint8_t pkt0_gen = dut->pb_alloc_pkt_gen_o;
  Step(dut, clk);
  dut->pb_alloc_req_i = 0;
  dut->ext_consumer_i = 0;

  dut->dbg_slot_i = pkt0_id;
  dut->eval();
  ExpectCheck(rep,
              dut->dbg_pkt_valid_o == 1 && dut->dbg_m0_rob_idx_o == 10 &&
                  dut->dbg_m1_rob_idx_o == 11 && dut->dbg_m2_rob_idx_o == 12 &&
                  dut->dbg_m0_rob_idx_o != dut->dbg_m1_rob_idx_o,
              "distinct_rob_idx",
              "members 0,1,2 keep distinct rob_idx {10,11,12}",
              "m0=" + std::to_string(dut->dbg_m0_rob_idx_o) +
                  " m1=" + std::to_string(dut->dbg_m1_rob_idx_o) +
                  " m2=" + std::to_string(dut->dbg_m2_rob_idx_o));

  // Complete m=2 first, then m=0, then m=1
  dut->comp_valid_i = 1;
  dut->comp_pkt_id_i = pkt0_id;
  dut->comp_pkt_gen_i = pkt0_gen;
  dut->comp_member_idx_i = 2;
  dut->comp_result_i = 0x3333ULL;
  Step(dut, clk);

  // Even though m=2 is done, m=2 cannot retire ahead of m=0!
  dut->ret_query_valid_i = 1;
  dut->ret_pkt_id_i = pkt0_id;
  dut->ret_rob_is_head_i = 0x4;  // m=2 bit
  dut->eval();
  ExpectCheck(rep, dut->instret_inc_o == 0, "no_ooo_retire",
              "m=2 does not retire ahead of m=0",
              "instret=" + std::to_string(dut->instret_inc_o));
  dut->ret_query_valid_i = 0;

  dut->comp_member_idx_i = 0;
  dut->comp_result_i = 0x1111ULL;
  Step(dut, clk);
  dut->comp_member_idx_i = 1;
  dut->comp_result_i = 0x2222ULL;
  Step(dut, clk);
  dut->comp_valid_i = 0;

  // Retire m=0 -> m=1 -> m=2 independently
  dut->ret_query_valid_i = 1;
  dut->ret_pkt_id_i = pkt0_id;
  dut->ret_commit_en_i = 1;

  dut->ret_rob_is_head_i = 0x1;
  dut->eval();
  ExpectCheck(rep,
              dut->instret_inc_o == 0x1 && dut->midval_preserved_o == 1 &&
                  dut->ret_midval_valid_o == 1 && dut->ret_midval_data_o == 0x1111ULL,
              "retire_m0_with_midval",
              "instret_inc=0b001, midval preserved with 0x1111",
              "instret=" + std::to_string(dut->instret_inc_o) +
                  " midval=" + mosaic::Hex(dut->ret_midval_data_o));
  Step(dut, clk);

  dut->ret_rob_is_head_i = 0x2;
  dut->eval();
  ExpectCheck(rep, dut->instret_inc_o == 0x2, "retire_m1",
              "instret_inc=0b010", "instret=" + std::to_string(dut->instret_inc_o));
  Step(dut, clk);

  dut->ret_rob_is_head_i = 0x4;
  dut->eval();
  ExpectCheck(rep, dut->instret_inc_o == 0x4, "retire_m2",
              "instret_inc=0b100", "instret=" + std::to_string(dut->instret_inc_o));
  Step(dut, clk);
  dut->ret_query_valid_i = 0;
  dut->ret_commit_en_i = 0;
  dut->eval();
  ExpectCheck(rep, dut->o_live_pkts_o == 0, "pkt0_freed",
              "packet slot freed after all 3 members retired",
              "live=" + std::to_string(dut->o_live_pkts_o));

  // 6. Oldest-fault priority
  MakeAluChain3(m, 20);
  DriveMembers(dut, m);
  dut->pb_alloc_req_i = 1;
  dut->eval();
  const uint8_t pkt_flt_id = dut->pb_alloc_pkt_id_o;
  const uint8_t pkt_flt_gen = dut->pb_alloc_pkt_gen_o;
  Step(dut, clk);
  dut->pb_alloc_req_i = 0;

  // Fault m=1 (cause 5), then m=0 (cause 2) -> oldest fault MUST be m=0, cause 2
  dut->comp_valid_i = 1;
  dut->comp_pkt_id_i = pkt_flt_id;
  dut->comp_pkt_gen_i = pkt_flt_gen;
  dut->comp_member_idx_i = 1;
  dut->comp_fault_i = 1;
  dut->comp_cause_i = 5;
  Step(dut, clk);

  dut->comp_member_idx_i = 0;
  dut->comp_fault_i = 1;
  dut->comp_cause_i = 2;
  Step(dut, clk);
  dut->comp_valid_i = 0;
  dut->comp_fault_i = 0;

  dut->ret_query_valid_i = 1;
  dut->ret_pkt_id_i = pkt_flt_id;
  dut->ret_rob_is_head_i = 0x1;
  dut->ret_commit_en_i = 1;
  dut->eval();
  ExpectCheck(rep,
              dut->pkt_fault_any_o == 1 && dut->pkt_fault_oldest_member_o == 0 &&
                  dut->pkt_fault_oldest_cause_o == 2 && dut->ret_trap_valid_o == 1 &&
                  dut->ret_trap_member_o == 0 && dut->ret_trap_cause_o == 2 &&
                  dut->instret_inc_o == 0,
              "oldest_fault_priority",
              "oldest fault member=0 cause=2 wins over younger m=1 fault",
              "m=" + std::to_string(dut->pkt_fault_oldest_member_o) +
                  " cause=" + std::to_string(dut->pkt_fault_oldest_cause_o));
  Step(dut, clk);
  dut->ret_query_valid_i = 0;
  dut->ret_commit_en_i = 0;
  ExpectCheck(rep, dut->o_live_pkts_o == 0 && dut->o_trap_ctr_o == 1,
              "trap_clears_pkt", "trap cleared packet and incremented trap_ctr",
              "live=" + std::to_string(dut->o_live_pkts_o));

  // 7. Mid-packet split-kill: kill younger m>=1, m=0 survives & retires!
  MakeAluChain3(m, 25);
  DriveMembers(dut, m);
  dut->pb_alloc_req_i = 1;
  dut->eval();
  const uint8_t pkt_sk_id = dut->pb_alloc_pkt_id_o;
  const uint8_t pkt_sk_gen = dut->pb_alloc_pkt_gen_o;
  Step(dut, clk);
  dut->pb_alloc_req_i = 0;

  dut->comp_valid_i = 1;
  dut->comp_pkt_id_i = pkt_sk_id;
  dut->comp_pkt_gen_i = pkt_sk_gen;
  dut->comp_member_idx_i = 0;
  dut->comp_result_i = 0x99887766ULL;
  Step(dut, clk);
  dut->comp_valid_i = 0;

  dut->split_kill_valid_i = 1;
  dut->split_kill_pkt_id_i = pkt_sk_id;
  dut->split_kill_pkt_gen_i = pkt_sk_gen;
  dut->split_kill_from_member_i = 1;  // kill m=1,2; m=0 survives!
  Step(dut, clk);
  dut->split_kill_valid_i = 0;

  dut->dbg_slot_i = pkt_sk_id;
  dut->ret_query_valid_i = 1;
  dut->ret_pkt_id_i = pkt_sk_id;
  dut->ret_rob_is_head_i = 0x1;
  dut->ret_commit_en_i = 1;
  dut->eval();
  ExpectCheck(rep,
              dut->dbg_pkt_valid_o == 1 && dut->dbg_m_active_o == 0x1 &&
                  dut->midval_preserved_o == 1 && dut->instret_inc_o == 0x1 &&
                  dut->ret_midval_data_o == 0x99887766ULL,
              "split_kill_surviving_older",
              "m=0 survives split-kill from m=1 and retires with midval=0x99887766",
              "active=" + std::to_string(dut->dbg_m_active_o) +
                  " midval=" + std::to_string(dut->midval_preserved_o));
  Step(dut, clk);
  dut->ret_query_valid_i = 0;
  dut->ret_commit_en_i = 0;
  ExpectCheck(rep, dut->o_live_pkts_o == 0 && dut->o_split_kill_ctr_o == 1,
              "split_kill_done_freed", "packet freed after surviving m=0 retired",
              "live=" + std::to_string(dut->o_live_pkts_o));

  // 8. Strictly non-atomic LOAD_MODIFY_STORE (EF-06):
  //    - `is_amo_o == 0` always
  //    - `sq_commit_auth_o` MUST NOT fire before store reaches ROB head
  //    - `sq_commit_auth_o` MUST NOT fire if load faulted
  MakeLoadModifyStore(m, 30, 2, 5);
  DriveMembers(dut, m);
  dut->pb_alloc_req_i = 1;
  dut->eval();
  const uint8_t pkt_lms_id = dut->pb_alloc_pkt_id_o;
  const uint8_t pkt_lms_gen = dut->pb_alloc_pkt_gen_o;
  Step(dut, clk);
  dut->pb_alloc_req_i = 0;

  dut->dbg_slot_i = pkt_lms_id;
  dut->eval();
  ExpectCheck(rep,
              dut->dbg_m0_lq_id_o == 2 && dut->dbg_m2_sq_id_o == 5,
              "lms_lq_sq_ids", "LQ=2 and SQ=5 preserved per member",
              "lq=" + std::to_string(dut->dbg_m0_lq_id_o) +
                  " sq=" + std::to_string(dut->dbg_m2_sq_id_o));

  // Complete load (0), modify (1), and store (2) cleanly
  dut->comp_valid_i = 1;
  dut->comp_pkt_id_i = pkt_lms_id;
  dut->comp_pkt_gen_i = pkt_lms_gen;
  dut->comp_member_idx_i = 0;
  dut->comp_result_i = 0x100ULL;
  Step(dut, clk);
  dut->comp_member_idx_i = 1;
  dut->comp_result_i = 0x101ULL;
  Step(dut, clk);
  dut->comp_member_idx_i = 2;
  dut->comp_result_i = 0ULL;
  Step(dut, clk);
  dut->comp_valid_i = 0;

  // While m=0 is ROB head (store m=2 is NOT ROB head!), sq_commit_auth_o MUST be 0!
  dut->ret_query_valid_i = 1;
  dut->ret_pkt_id_i = pkt_lms_id;
  dut->ret_rob_is_head_i = 0x1;  // m=0 at head, store m=2 NOT at head
  dut->eval();
  ExpectCheck(rep, dut->sq_commit_auth_o == 0 && dut->is_amo_o == 0,
              "lms_no_early_store_auth",
              "sq_commit_auth_o=0 before store reaches ROB head, is_amo_o=0",
              "auth=" + std::to_string(dut->sq_commit_auth_o) +
                  " amo=" + std::to_string(dut->is_amo_o));

  // Retire m=0, then m=1
  dut->ret_commit_en_i = 1;
  Step(dut, clk);  // retires m=0
  dut->ret_rob_is_head_i = 0x2;
  dut->eval();
  ExpectCheck(rep, dut->sq_commit_auth_o == 0, "lms_store_still_not_head",
              "sq_commit_auth_o=0 while m=1 is ROB head",
              "auth=" + std::to_string(dut->sq_commit_auth_o));
  Step(dut, clk);  // retires m=1

  // Now store m=2 reaches ROB head!
  dut->ret_rob_is_head_i = 0x4;
  dut->eval();
  ExpectCheck(rep,
              dut->sq_commit_auth_o == 1 && dut->sq_commit_id_o == 5 &&
                  dut->is_amo_o == 0 && dut->instret_inc_o == 0x4,
              "lms_store_auth_at_head",
              "sq_commit_auth_o=1 with sq_id=5 at ROB head and is_amo_o=0",
              "auth=" + std::to_string(dut->sq_commit_auth_o) +
                  " sq_id=" + std::to_string(dut->sq_commit_id_o) +
                  " amo=" + std::to_string(dut->is_amo_o));
  Step(dut, clk);  // retires store m=2
  dut->ret_query_valid_i = 0;
  dut->ret_commit_en_i = 0;

  // 8b. Load fault in LOAD_MODIFY_STORE blocks store authorization even if rob_is_head=3'b100!
  MakeLoadModifyStore(m, 40, 3, 6);
  DriveMembers(dut, m);
  dut->pb_alloc_req_i = 1;
  dut->eval();
  const uint8_t pkt_lf_id = dut->pb_alloc_pkt_id_o;
  const uint8_t pkt_lf_gen = dut->pb_alloc_pkt_gen_o;
  Step(dut, clk);
  dut->pb_alloc_req_i = 0;

  dut->comp_valid_i = 1;
  dut->comp_pkt_id_i = pkt_lf_id;
  dut->comp_pkt_gen_i = pkt_lf_gen;
  dut->comp_member_idx_i = 0;
  dut->comp_fault_i = 1;
  dut->comp_cause_i = 13;  // load page fault
  Step(dut, clk);
  dut->comp_member_idx_i = 2;
  dut->comp_fault_i = 0;
  Step(dut, clk);
  dut->comp_valid_i = 0;

  dut->ret_query_valid_i = 1;
  dut->ret_pkt_id_i = pkt_lf_id;
  dut->ret_rob_is_head_i = 0x4;
  dut->eval();
  ExpectCheck(rep, dut->sq_commit_auth_o == 0 && dut->is_amo_o == 0,
              "lms_load_fault_blocks_store",
              "sq_commit_auth_o=0 when load member faulted",
              "auth=" + std::to_string(dut->sq_commit_auth_o));
  dut->ret_rob_is_head_i = 0x1;
  dut->ret_commit_en_i = 1;
  dut->eval();
  ExpectCheck(rep, dut->ret_trap_valid_o == 1 && dut->ret_trap_cause_o == 13,
              "lms_load_fault_traps",
              "load trap fires cleanly with cause 13",
              "trap=" + std::to_string(dut->ret_trap_valid_o));
  Step(dut, clk);
  dut->ret_query_valid_i = 0;
  dut->ret_commit_en_i = 0;

  // 9. PKT_SLOTS=8 full table pressure & stale completion rejection
  for (uint8_t s = 0; s < 8; ++s) {
    MakeShiftAdd(m);
    m[0].rob_idx = static_cast<uint8_t>(s * 2);
    m[1].rob_idx = static_cast<uint8_t>(s * 2 + 1);
    DriveMembers(dut, m);
    dut->pb_alloc_req_i = 1;
    dut->eval();
    ExpectCheck(rep, dut->pb_alloc_ok_o == 1,
                "slot_fill_" + std::to_string(s),
                "slot allocated", "ok=0");
    Step(dut, clk);
  }
  dut->eval();
  ExpectCheck(rep, dut->o_live_pkts_o == 8 && dut->pb_alloc_ok_o == 0,
              "slot_table_full", "8 live packets and 9th alloc backpressured",
              "live=" + std::to_string(dut->o_live_pkts_o) +
                  " ok=" + std::to_string(dut->pb_alloc_ok_o));
  dut->pb_alloc_req_i = 0;

  // Flush frees all 8 slots, and stale gen completion on slot 0 is ignored
  dut->flush_i = 1;
  Step(dut, clk);
  dut->flush_i = 0;
  ExpectCheck(rep, dut->o_live_pkts_o == 0, "flush_clears_8_slots",
              "live=0 after flush", "live=" + std::to_string(dut->o_live_pkts_o));

  // Reallocate slot 0 and verify old pkt0_gen completion does NOT mutate new packet
  MakeShiftAdd(m);
  DriveMembers(dut, m);
  dut->pb_alloc_req_i = 1;
  dut->eval();
  const uint8_t new_id = dut->pb_alloc_pkt_id_o;
  const uint8_t new_gen = dut->pb_alloc_pkt_gen_o;
  Step(dut, clk);
  dut->pb_alloc_req_i = 0;

  dut->comp_valid_i = 1;
  dut->comp_pkt_id_i = new_id;
  dut->comp_pkt_gen_i = pkt0_gen;  // stale gen!
  dut->comp_member_idx_i = 0;
  Step(dut, clk);
  dut->comp_valid_i = 0;

  dut->dbg_slot_i = new_id;
  dut->eval();
  ExpectCheck(rep, dut->dbg_m_done_o == 0 && new_gen != pkt0_gen,
              "stale_pkt_gen_rejected",
              "stale pkt_gen completion ignored",
              "done=" + std::to_string(dut->dbg_m_done_o));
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
  Vmosaic_dataflow_fusion dut;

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
