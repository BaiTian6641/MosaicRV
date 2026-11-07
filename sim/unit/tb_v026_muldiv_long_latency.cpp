// V-026: CASE=muldiv.long_latency_and_reuse
//
// End-to-end verification of long-latency M-extension execution (mosaic_md_unit
// + mosaic_muldiv) coupled to writeback arbitration (mosaic_wb_arbiter), ROB
// completion (mosaic_rob), rename/recovery tag liveness (mosaic_recovery),
// physical register file writes (mosaic_prf), and epoch reconfiguration drain
// (mosaic_owner_fsm).

#include <cstdint>
#include <cstdio>
#include <sstream>
#include <string>

#include "Vmosaic_stage12_invariants_tb.h"
#include "sim_common.h"
#include "verilated.h"

namespace {

enum MdOp : uint8_t {
  MD_MUL    = 0,
  MD_MULH   = 1,
  MD_MULHSU = 2,
  MD_MULHU  = 3,
  MD_DIV    = 4,
  MD_DIVU   = 5,
  MD_REM    = 6,
  MD_REMU   = 7,
};

uint64_t sext32(uint64_t x) {
  return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(x & 0xFFFFFFFFULL)));
}

uint64_t RefMdCalc(uint8_t op, bool is_w, uint64_t a, uint64_t b) {
  if (is_w) {
    uint32_t aw = static_cast<uint32_t>(a & 0xFFFFFFFFULL);
    uint32_t bw = static_cast<uint32_t>(b & 0xFFFFFFFFULL);
    int32_t as = static_cast<int32_t>(aw);
    int32_t bs = static_cast<int32_t>(bw);
    uint32_t res32 = 0;
    switch (op) {
      case MD_MUL:
        res32 = static_cast<uint32_t>(as * bs);
        break;
      case MD_DIV:
        if (bs == 0) {
          res32 = 0xFFFFFFFFU;
        } else if (as == INT32_MIN && bs == -1) {
          res32 = static_cast<uint32_t>(INT32_MIN);
        } else {
          res32 = static_cast<uint32_t>(as / bs);
        }
        break;
      case MD_DIVU:
        res32 = (bw == 0) ? 0xFFFFFFFFU : (aw / bw);
        break;
      case MD_REM:
        if (bs == 0) {
          res32 = aw;
        } else if (as == INT32_MIN && bs == -1) {
          res32 = 0;
        } else {
          res32 = static_cast<uint32_t>(as % bs);
        }
        break;
      case MD_REMU:
        res32 = (bw == 0) ? aw : (aw % bw);
        break;
      default:
        res32 = 0;
        break;
    }
    return sext32(res32);
  }

  __int128 as128 = static_cast<__int128>(static_cast<int64_t>(a));
  __int128 bs128 = static_cast<__int128>(static_cast<int64_t>(b));
  unsigned __int128 au128 = static_cast<unsigned __int128>(a);
  unsigned __int128 bu128 = static_cast<unsigned __int128>(b);

  switch (op) {
    case MD_MUL:
      return static_cast<uint64_t>(au128 * bu128);
    case MD_MULH:
      return static_cast<uint64_t>(static_cast<unsigned __int128>(as128 * bs128) >> 64);
    case MD_MULHSU: {
      __int128 prod = as128 * static_cast<__int128>(bu128);
      return static_cast<uint64_t>(static_cast<unsigned __int128>(prod) >> 64);
    }
    case MD_MULHU:
      return static_cast<uint64_t>((au128 * bu128) >> 64);
    case MD_DIV: {
      int64_t as = static_cast<int64_t>(a);
      int64_t bs = static_cast<int64_t>(b);
      if (bs == 0) return ~0ULL;
      if (as == INT64_MIN && bs == -1) return static_cast<uint64_t>(INT64_MIN);
      return static_cast<uint64_t>(as / bs);
    }
    case MD_DIVU:
      return (b == 0) ? ~0ULL : (a / b);
    case MD_REM: {
      int64_t as = static_cast<int64_t>(a);
      int64_t bs = static_cast<int64_t>(b);
      if (bs == 0) return a;
      if (as == INT64_MIN && bs == -1) return 0ULL;
      return static_cast<uint64_t>(as % bs);
    }
    case MD_REMU:
      return (b == 0) ? a : (a % b);
    default:
      return 0ULL;
  }
}

void ClearInputs(Vmosaic_stage12_invariants_tb* dut) {
  dut->md_req_valid_i = 0;
  dut->md_req_op_i = 0;
  dut->md_req_w_i = 0;
  dut->md_req_a_i = 0;
  dut->md_req_b_i = 0;
  dut->md_req_rob_index_i = 0;
  dut->md_req_rob_gen_i = 0;
  dut->md_req_uop_index_i = 0;
  dut->md_req_dst_tag_i = 0;
  dut->md_req_dst_gen_i = 0;
  dut->md_flush_i = 0;
  dut->md_connect_wb_i = 1;
  dut->md_wb_ready_i = 1;

  for (int s = 0; s < 4; ++s) {
    dut->wb_valid_i[s] = 0;
    dut->wb_rob_index_i[s] = 0;
    dut->wb_rob_gen_i[s] = 0;
    dut->wb_uop_index_i[s] = 0;
    dut->wb_tag_i[s] = 0;
    dut->wb_gen_i[s] = 0;
    dut->wb_x0_i[s] = 0;
    dut->wb_value_valid_i[s] = 0;
    dut->wb_value_i[s] = 0;
    dut->wb_exc_valid_i[s] = 0;
    dut->wb_is_store_i[s] = 0;
    dut->wb_is_load_i[s] = 0;
  }
  dut->wb_q_valid_i = 0;
  dut->wb_q_tag0_i = 0;
  dut->wb_q_tag1_i = 0;
  dut->wb_q_tag2_i = 0;
  dut->wb_q_gen0_i = 0;
  dut->wb_q_gen1_i = 0;
  dut->wb_q_gen2_i = 0;

  dut->prf_rd_valid_i = 0;
  dut->prf_rd_tag0_i = 0;
  dut->prf_rd_tag1_i = 0;
  dut->prf_rd_tag2_i = 0;
  dut->prf_rd_tag3_i = 0;
  dut->prf_rd_gen0_i = 0;
  dut->prf_rd_gen1_i = 0;
  dut->prf_rd_gen2_i = 0;
  dut->prf_rd_gen3_i = 0;

  dut->rec_alloc_valid_i = 0;
  dut->rec_alloc_rd_i = 0;
  dut->rec_alloc_rob_gen_i = 0;
  dut->rec_ckpt_valid_i = 0;
  dut->rec_ckpt_rob_gen_i = 0;
  dut->rec_commit_valid_i = 0;
  dut->rec_commit_rd_i = 0;
  dut->rec_commit_tag_i = 0;
  dut->rec_commit_gen_i = 0;
  dut->rec_rob_retire_i = 0;
  dut->rec_free_valid_i = 0;
  dut->rec_free_tag_i = 0;
  dut->rec_free_gen_i = 0;
  dut->rec_redirect0_valid_i = 0;
  dut->rec_redirect0_rob_gen_i = 0;
  dut->rec_redirect0_pc_i = 0;
  dut->rec_redirect0_is_fault_i = 0;

  dut->rob_alloc_valid0_i = 0;
  dut->rob_alloc_tag0_i = 0;
  dut->rob_alloc_pc0_i = 0;
  dut->rob_alloc_num_uops0_i = 1;
  dut->rob_alloc_exc0_i = 0;
  dut->rob_alloc_open0_i = 0;
  dut->rob_retire_req0_i = 0;
  dut->rob_flush_valid_i = 0;

  dut->ren_use_for_wb_i = 0;
  dut->ren1_alloc_req_i = 0;
  dut->ren1_alloc_rd_i = 0;
  dut->ren1_rs0_addr_i = 0;
  dut->ren1_rs1_addr_i = 0;
  dut->ren1_wb_valid_i = 0;
  dut->ren1_wb_tag_i = 0;
  dut->ren1_wb_gen_i = 0;
  dut->ren1_free_valid_i = 0;
  dut->ren1_free_tag_i = 0;
  dut->ren1_free_gen_i = 0;
  dut->ren1_commit_valid_i = 0;
  dut->ren1_commit_rd_i = 0;
  dut->ren1_commit_tag_i = 0;
  dut->ren1_commit_gen_i = 0;
  dut->ren1_ckpt_valid_i = 0;
  dut->ren1_squash_i = 0;
  dut->ren1_flush_restore_i = 0;

  dut->ren2_alloc_req0_i = 0;
  dut->ren2_alloc_req1_i = 0;
  dut->ren2_alloc_rd0_i = 0;
  dut->ren2_alloc_rd1_i = 0;
  dut->ren2_alloc_bias_en_i = 0;
  dut->ren2_alloc_bias_bank0_i = 0;
  dut->ren2_alloc_bias_bank1_i = 0;
  dut->ren2_rs0_addr_i = 0;
  dut->ren2_rs1_addr_i = 0;
  dut->ren2_rs3_addr_i = 0;
  dut->ren2_rs4_addr_i = 0;
  dut->ren2_wb_valid_i = 0;
  dut->ren2_wb_tag_i = 0;
  dut->ren2_wb_gen_i = 0;
  dut->ren2_free_valid_i = 0;
  dut->ren2_free_tag_i = 0;
  dut->ren2_free_gen_i = 0;
  dut->ren2_commit_valid0_i = 0;
  dut->ren2_commit_valid1_i = 0;
  dut->ren2_commit_rd0_i = 0;
  dut->ren2_commit_rd1_i = 0;
  dut->ren2_commit_tag0_i = 0;
  dut->ren2_commit_tag1_i = 0;
  dut->ren2_commit_gen0_i = 0;
  dut->ren2_commit_gen1_i = 0;
  dut->ren2_ckpt_valid_i = 0;
  dut->ren2_squash_i = 0;
  dut->ren2_flush_restore_i = 0;

  dut->rfifo_p_valid_i = 0;
  for (int p = 0; p < 3; ++p) {
    dut->rfifo_p_rob_index_i[p] = 0;
    dut->rfifo_p_rob_gen_i[p] = 0;
    dut->rfifo_p_uop_index_i[p] = 0;
    dut->rfifo_p_data_i[p] = 0;
    dut->rfifo_p_exc_i[p] = 0;
  }
  dut->rfifo_c_ready_i = 0;
  dut->rfifo_kill_valid_i = 0;
  dut->rfifo_kill_all_i = 0;
  dut->rfifo_kill_rob_index_i = 0;
  dut->rfifo_kill_rob_gen_i = 0;

  dut->rlink_req_valid_i = 0;
  dut->rlink_rem_req_ready_i = 1;
  dut->rlink_rem_rsp_valid_i = 0;
  dut->rlink_rsp_ready_i = 1;
  dut->rlink_kill_valid_i = 0;
  dut->rlink_flush_valid_i = 0;

  dut->iq_ins_valid_i = 0;
  dut->iq_wu_override_i = 0;
  dut->iq_wu_valid_i = 0;
  dut->iq_grant_enable_i = 0;
  dut->iq_grant_ready_i = 0;
  dut->iq_kill_valid_i = 0;

  dut->lease_req_valid_i = 0;
  dut->lease_req_mask_i = 0;
  dut->lease_rel_valid_i = 0;
  dut->lease_can_valid_i = 0;

  dut->owner_ctrl_valid_i = 0;
  dut->owner_ctrl_seq_i = 0;
  dut->owner_ack_valid_i = 0;
  dut->owner_uop_new_i = 0;
  dut->owner_uop_done_i = 0;
  dut->owner_res_new_i = 0;
  dut->owner_res_done_i = 0;
  dut->owner_crd_new_i = 0;
  dut->owner_crd_done_i = 0;

  dut->arb_req_valid_i = 0;
  dut->arb_srv_busy_i = 0;
}

void Tick(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  dut->clk = 0;
  dut->eval();
  ++(*cycle);
}

void ResetDut(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle) {
  ClearInputs(dut);
  dut->rst = 1;
  for (int i = 0; i < 4; ++i) Tick(dut, cycle);
  dut->rst = 0;
  dut->eval();
}

struct AllocBundle {
  uint32_t rob_idx;
  uint32_t rob_gen;
  uint32_t rec_gen;
  uint32_t dst_tag;
  uint32_t dst_gen;
  uint32_t old_tag;
  uint32_t old_gen;
};

AllocBundle AllocateOp(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle,
                       uint32_t* next_rec_gen, uint8_t rd, bool take_ckpt,
                       mosaic::Reporter* rep, const std::string& label) {
  uint32_t rgen = (*next_rec_gen)++;
  dut->rec_alloc_valid_i = 1;
  dut->rec_alloc_rd_i = rd;
  dut->rec_alloc_rob_gen_i = rgen;
  dut->rec_ckpt_valid_i = take_ckpt ? 1 : 0;
  dut->rec_ckpt_rob_gen_i = rgen;

  dut->rob_alloc_valid0_i = 1;
  dut->rob_alloc_num_uops0_i = 1;
  dut->rob_alloc_pc0_i = 0x1000ULL + (rgen * 4ULL);
  dut->eval();

  AllocBundle b{};
  b.rec_gen = rgen;
  b.dst_tag = dut->rec_alloc_new_tag_o;
  b.dst_gen = dut->rec_alloc_new_gen_o;
  b.old_tag = dut->rec_alloc_old_tag_o;
  b.old_gen = dut->rec_alloc_old_gen_o;

  dut->rob_alloc_tag0_i = b.dst_tag;
  dut->eval();
  b.rob_idx = dut->rob_alloc_index0_o;
  b.rob_gen = dut->rob_alloc_gen0_o;

  rep->Check(dut->rec_alloc_accepted_o == 1, label + ": rec alloc accepted");
  rep->Check(dut->rob_alloc_ok0_o == 1, label + ": rob alloc accepted");

  Tick(dut, cycle);
  dut->rec_alloc_valid_i = 0;
  dut->rec_ckpt_valid_i = 0;
  dut->rob_alloc_valid0_i = 0;
  dut->eval();
  return b;
}

uint64_t ReadPrf(Vmosaic_stage12_invariants_tb* dut, uint64_t* cycle,
                 uint32_t tag, uint32_t gen, bool* ok_out) {
  dut->prf_rd_valid_i = 0x1;
  dut->prf_rd_tag0_i = tag;
  dut->prf_rd_gen0_i = gen;
  dut->eval();
  if (ok_out) {
    *ok_out = ((dut->prf_rsp_valid_o & 1u) != 0) &&
              ((dut->prf_rsp_gen_mismatch_o & 1u) == 0) &&
              ((dut->prf_rsp_never_written_o & 1u) == 0);
  }
  uint64_t val = dut->prf_rsp_data0_o;
  Tick(dut, cycle);
  dut->prf_rd_valid_i = 0;
  dut->eval();
  return val;
}

struct MdDirectedCase {
  const char* name;
  uint8_t op;
  bool is_w;
  uint64_t rs1;
  uint64_t rs2;
};

const MdDirectedCase kDirectedCases[32] = {
    {"mul_zero",          MD_MUL,    false, 0ULL,                   0x123456789ABCDEF0ULL},
    {"mul_basic",         MD_MUL,    false, 7ULL,                   9ULL},
    {"mul_neg_one",       MD_MUL,    false, ~0ULL,                  42ULL},
    {"mul_max_min",       MD_MUL,    false, 0x7FFFFFFFFFFFFFFFULL,  0x8000000000000000ULL},
    {"mulh_signed_neg",   MD_MULH,   false, ~2ULL,                  5ULL},
    {"mulh_min_min",      MD_MULH,   false, 0x8000000000000000ULL,  0x8000000000000000ULL},
    {"mulh_max_max",      MD_MULH,   false, 0x7FFFFFFFFFFFFFFFULL,  0x7FFFFFFFFFFFFFFFULL},
    {"mulhsu_neg_pos",    MD_MULHSU, false, ~0ULL,                  0xFFFFFFFFFFFFFFFFULL},
    {"mulhsu_min_maxu",   MD_MULHSU, false, 0x8000000000000000ULL,  0xFFFFFFFFFFFFFFFFULL},
    {"mulhu_maxu_maxu",   MD_MULHU,  false, 0xFFFFFFFFFFFFFFFFULL,  0xFFFFFFFFFFFFFFFFULL},
    {"mulhu_high_bits",   MD_MULHU,  false, 0xFEDCBA9876543210ULL,  0x1020304050607080ULL},
    {"mulw_sign_ext",     MD_MUL,    true,  0x1234567840000000ULL,  0xAABBCCDD00000002ULL},
    {"mulw_upper_garb",   MD_MUL,    true,  0xFFFFFFFF00000007ULL,  0xdeadbeef00000009ULL},
    {"div_basic_pos",     MD_DIV,    false, 100ULL,                 7ULL},
    {"div_neg_pos",       MD_DIV,    false, static_cast<uint64_t>(-100LL), 7ULL},
    {"div_pos_neg",       MD_DIV,    false, 100ULL,                 static_cast<uint64_t>(-7LL)},
    {"div_by_zero",       MD_DIV,    false, 0x123456789ABCDEF0ULL,  0ULL},
    {"div_min_neg1_ovf",  MD_DIV,    false, 0x8000000000000000ULL,  ~0ULL},
    {"divu_maxu_small",   MD_DIVU,   false, 0xFFFFFFFFFFFFFFFFULL,  3ULL},
    {"divu_by_zero",      MD_DIVU,   false, 999999ULL,              0ULL},
    {"divu_msb_set",      MD_DIVU,   false, 0x8000000000000000ULL,  0x4000000000000000ULL},
    {"rem_basic_pos",     MD_REM,    false, 100ULL,                 7ULL},
    {"rem_neg_pos",       MD_REM,    false, static_cast<uint64_t>(-100LL), 7ULL},
    {"rem_by_zero",       MD_REM,    false, 0xCAFEBABE12345678ULL,  0ULL},
    {"rem_min_neg1_ovf",  MD_REM,    false, 0x8000000000000000ULL,  ~0ULL},
    {"remu_maxu_small",   MD_REMU,   false, 0xFFFFFFFFFFFFFFFFULL,  10ULL},
    {"remu_by_zero",      MD_REMU,   false, 0xdeadbeefcafebabeULL,  0ULL},
    {"divw_sign_ext",     MD_DIV,    true,  0x0000000180000000ULL,  0x0000000000000002ULL},
    {"divw_min_neg1",     MD_DIV,    true,  0x1234567880000000ULL,  0x00000000FFFFFFFFULL},
    {"divuw_by_zero",     MD_DIVU,   true,  0x0000000012345678ULL,  0xFFFFFFFF00000000ULL},
    {"remw_neg_dividend", MD_REM,    true,  0x00000000FFFFFF9CULL,  0x0000000000000007ULL},
    {"remuw_upper_garb",  MD_REMU,   true,  0x99999999FFFFFFFFULL,  0x777777770000000AULL},
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  mosaic::Options opts;
  std::string err;
  if (!mosaic::Options::Parse(argc, argv, &opts, &err)) {
    std::fprintf(stderr, "ERROR: %s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  mosaic::Reporter rep(opts, "verilator");

  auto* dut = new Vmosaic_stage12_invariants_tb;
  uint64_t cycle = 0;
  uint32_t next_rec_gen = 1;
  ResetDut(dut, &cycle);

  // ---------------------------------------------------------------------------
  // Phase 1: 32 Directed M-extension cases through u_md -> u_wb -> u_rob/u_prf
  // ---------------------------------------------------------------------------
  for (int i = 0; i < 32; ++i) {
    const auto& tc = kDirectedCases[i];
    std::string label = std::string("dir[") + std::to_string(i) + ":" + tc.name + "]";
    uint8_t rd = static_cast<uint8_t>((i % 30) + 1);
    AllocBundle b = AllocateOp(dut, &cycle, &next_rec_gen, rd, false, &rep, label);

    uint32_t wr_before = dut->wb_wr_ctr_o;
    uint32_t rob_ok_before = dut->wb_rob_ok_ctr_o;

    rep.Check(dut->md_req_ready_o == 1 && dut->md_busy_o == 0,
              label + ": md idle before issue");

    dut->md_req_valid_i = 1;
    dut->md_req_op_i = tc.op;
    dut->md_req_w_i = tc.is_w ? 1 : 0;
    dut->md_req_a_i = tc.rs1;
    dut->md_req_b_i = tc.rs2;
    dut->md_req_rob_index_i = b.rob_idx;
    dut->md_req_rob_gen_i = b.rob_gen;
    dut->md_req_uop_index_i = 0;
    dut->md_req_dst_tag_i = b.dst_tag;
    dut->md_req_dst_gen_i = b.dst_gen;
    dut->eval();

    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;
    dut->eval();

    // While iterating, attempt a bogey request on cycle 1 to prove !req_ready
    // rejects new requests without corrupting the in-flight operation.
    rep.Check(dut->md_busy_o == 1 && dut->md_req_ready_o == 0,
              label + ": md busy on cycle 1");
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_MUL;
    dut->md_req_a_i = 0xDEADULL;
    dut->md_req_b_i = 0xBEEFULL;
    dut->md_req_dst_tag_i = (b.dst_tag + 1) & 0x7FU;
    dut->eval();
    rep.Check(dut->md_req_ready_o == 0, label + ": bogey request refused while busy");
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;
    dut->eval();

    // Wait for completion; verify exact operand-independent latency (32 cycles
    // for 32-bit W forms, 64 cycles for 64-bit forms from issue to wb_valid).
    int expected_lat = tc.is_w ? 32 : 64;
    int elapsed = 1;
    while (dut->md_wb_valid_o == 0 && elapsed < 80) {
      Tick(dut, &cycle);
      ++elapsed;
    }
    rep.Check(dut->md_wb_valid_o == 1, label + ": md_wb_valid_o asserted");
    rep.Check(elapsed == expected_lat,
              label + ": exact latency " + std::to_string(elapsed) +
                  " == " + std::to_string(expected_lat));

    uint64_t exp_val = RefMdCalc(tc.op, tc.is_w, tc.rs1, tc.rs2);
    rep.Check(dut->md_wb_value_o == exp_val,
              label + ": md_wb_value_o matches oracle");
    rep.Check(dut->md_wb_dst_tag_o == b.dst_tag &&
                  dut->md_wb_dst_gen_o == b.dst_gen &&
                  dut->md_wb_rob_index_o == b.rob_idx &&
                  dut->md_wb_rob_gen_o == b.rob_gen,
              label + ": md_wb metadata preserved");

    // Step WB arbiter: Tick 1 captures into pend_ev[0], Tick 2 publishes into
    // PRF + ROB + Recovery.
    Tick(dut, &cycle);
    Tick(dut, &cycle);

    rep.Check(dut->wb_wr_ctr_o == wr_before + 1, label + ": wb_wr_ctr incremented");
    rep.Check(dut->wb_rob_ok_ctr_o == rob_ok_before + 1, label + ": rob_ok_ctr incremented");
    rep.Check(dut->rob_head_complete0_o == 1 && dut->rob_head_ready0_o == 1,
              label + ": ROB head ready to retire");

    bool gen_ok = false;
    uint64_t prf_val = ReadPrf(dut, &cycle, b.dst_tag, b.dst_gen, &gen_ok);
    rep.Check(gen_ok && prf_val == exp_val,
              label + ": PRF holds exact result with matching generation");

    // Retire the op from ROB and commit in Recovery (commit automatically
    // releases superseded cmt_map[rd])
    dut->rob_retire_req0_i = 1;
    dut->rec_commit_valid_i = 1;
    dut->rec_commit_rd_i = rd;
    dut->rec_commit_tag_i = b.dst_tag;
    dut->rec_commit_gen_i = b.dst_gen;
    dut->rec_rob_retire_i = 1;
    Tick(dut, &cycle);
    dut->rob_retire_req0_i = 0;
    dut->rec_commit_valid_i = 0;
    dut->rec_rob_retire_i = 0;
    dut->eval();
  }

  // ---------------------------------------------------------------------------
  // Phase 2: Held-result stability under downstream WB backpressure & ST_DONE flush
  // ---------------------------------------------------------------------------
  {
    dut->md_connect_wb_i = 0;
    dut->md_wb_ready_i = 0;
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_DIV;
    dut->md_req_w_i = 0;
    dut->md_req_a_i = 0x7FFFFFFFFFFFFFFFULL;
    dut->md_req_b_i = 13ULL;
    dut->md_req_rob_index_i = 5;
    dut->md_req_rob_gen_i = 2;
    dut->md_req_dst_tag_i = 40;
    dut->md_req_dst_gen_i = 3;
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;

    while (dut->md_wb_valid_o == 0) {
      Tick(dut, &cycle);
    }
    uint64_t exp_held = RefMdCalc(MD_DIV, false, 0x7FFFFFFFFFFFFFFFULL, 13ULL);
    for (int hold = 0; hold < 6; ++hold) {
      rep.Check(dut->md_wb_valid_o == 1, "held_backpressure: wb_valid stays 1");
      rep.Check(dut->md_wb_value_o == exp_held, "held_backpressure: wb_value stable");
      rep.Check(dut->md_wb_dst_tag_o == 40 && dut->md_wb_dst_gen_o == 3,
                "held_backpressure: dst identity stable");
      Tick(dut, &cycle);
    }

    // Flush while in ST_DONE (holding unaccepted result)
    uint32_t killed_before = dut->md_killed_res_ctr_o;
    dut->md_flush_i = 1;
    Tick(dut, &cycle);
    dut->md_flush_i = 0;
    dut->eval();
    rep.Check(dut->md_wb_valid_o == 0 && dut->md_busy_o == 0 && dut->md_req_ready_o == 1,
              "st_done_flush: held result killed cleanly and ready restored");
    rep.Check(dut->md_killed_res_ctr_o == killed_before + 1,
              "st_done_flush: killed_res_ctr incremented");
    dut->md_connect_wb_i = 1;
    dut->md_wb_ready_i = 1;
  }

  // ---------------------------------------------------------------------------
  // Phase 3: Mid-iteration flush (kill in flight) + immediate new M op
  // ---------------------------------------------------------------------------
  {
    AllocBundle b_kill = AllocateOp(dut, &cycle, &next_rec_gen, 5, false, &rep, "mid_flush_kill");
    uint32_t wr_before = dut->wb_wr_ctr_o;

    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_DIVU;
    dut->md_req_w_i = 0;
    dut->md_req_a_i = 0xFEDCBA9876543210ULL;
    dut->md_req_b_i = 0x1234ULL;
    dut->md_req_rob_index_i = b_kill.rob_idx;
    dut->md_req_rob_gen_i = b_kill.rob_gen;
    dut->md_req_dst_tag_i = b_kill.dst_tag;
    dut->md_req_dst_gen_i = b_kill.dst_gen;
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;

    for (int c = 0; c < 20; ++c) {
      rep.Check(dut->md_busy_o == 1 && dut->md_wb_valid_o == 0,
                "mid_flush: still iterating");
      Tick(dut, &cycle);
    }

    // Pulse flush on u_md, u_rob, and u_recovery
    dut->md_flush_i = 1;
    dut->rob_flush_valid_i = 1;
    dut->rec_redirect0_valid_i = 1;
    dut->rec_redirect0_is_fault_i = 1;
    dut->rec_redirect0_rob_gen_i = b_kill.rec_gen;
    Tick(dut, &cycle);
    dut->md_flush_i = 0;
    dut->rob_flush_valid_i = 0;
    dut->rec_redirect0_valid_i = 0;
    dut->rec_redirect0_is_fault_i = 0;
    dut->eval();

    rep.Check(dut->md_busy_o == 0 && dut->md_req_ready_o == 1 && dut->md_wb_valid_o == 0,
              "mid_flush: md immediately idle and ready after mid-iteration flush");

    // Immediately issue a new MUL on the next cycle
    AllocBundle b_new = AllocateOp(dut, &cycle, &next_rec_gen, 5, false, &rep, "post_flush_mul");
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_MUL;
    dut->md_req_w_i = 0;
    dut->md_req_a_i = 1234567ULL;
    dut->md_req_b_i = 7654321ULL;
    dut->md_req_rob_index_i = b_new.rob_idx;
    dut->md_req_rob_gen_i = b_new.rob_gen;
    dut->md_req_dst_tag_i = b_new.dst_tag;
    dut->md_req_dst_gen_i = b_new.dst_gen;
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;

    while (dut->md_wb_valid_o == 0) {
      Tick(dut, &cycle);
    }
    uint64_t exp_mul = RefMdCalc(MD_MUL, false, 1234567ULL, 7654321ULL);
    rep.Check(dut->md_wb_value_o == exp_mul, "post_flush_mul: exact result");
    Tick(dut, &cycle);

    for (int c = 0; c < 60; ++c) {
      Tick(dut, &cycle);
    }
    rep.Check(dut->wb_wr_ctr_o == wr_before + 1,
              "mid_flush: only the post-flush MUL wrote PRF; killed DIV never wrote");
  }

  // ---------------------------------------------------------------------------
  // Phase 4: Same-tag reuse with bumped generation & late stale M completion rejection
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    next_rec_gen = 1;

    // Allocate speculative M op on x6 in u_recovery (with checkpoint) -> gets tag T_spec (32), gen G_old (0)
    uint32_t spec_rgen = next_rec_gen++;
    dut->rec_alloc_valid_i = 1;
    dut->rec_alloc_rd_i = 6;
    dut->rec_alloc_rob_gen_i = spec_rgen;
    dut->rec_ckpt_valid_i = 1;
    dut->rec_ckpt_rob_gen_i = spec_rgen;
    dut->eval();
    uint32_t spec_dst_tag = dut->rec_alloc_new_tag_o;
    uint32_t spec_dst_gen = dut->rec_alloc_new_gen_o;
    rep.Check(dut->rec_alloc_accepted_o == 1, "reuse_spec_md: rec alloc accepted");
    Tick(dut, &cycle);
    dut->rec_alloc_valid_i = 0;
    dut->rec_ckpt_valid_i = 0;
    dut->eval();

    // Release T_spec back to the free list and rotate alloc_ptr around the
    // other 63 free tags until alloc_ptr points back to T_spec.
    dut->rec_free_valid_i = 1;
    dut->rec_free_tag_i = spec_dst_tag;
    dut->rec_free_gen_i = spec_dst_gen;
    Tick(dut, &cycle);
    dut->rec_free_valid_i = 0;
    dut->eval();

    int num_other_free = static_cast<int>(dut->rec_free_count_o) - 1;
    for (int k = 0; k < num_other_free; ++k) {
      uint32_t rgen = next_rec_gen++;
      dut->rec_alloc_valid_i = 1;
      dut->rec_alloc_rd_i = 7;
      dut->rec_alloc_rob_gen_i = rgen;
      dut->eval();
      uint32_t c_tag = dut->rec_alloc_new_tag_o;
      uint32_t c_gen = dut->rec_alloc_new_gen_o;
      Tick(dut, &cycle);
      dut->rec_alloc_valid_i = 0;

      dut->rec_free_valid_i = 1;
      dut->rec_free_tag_i = c_tag;
      dut->rec_free_gen_i = c_gen;
      Tick(dut, &cycle);
      dut->rec_free_valid_i = 0;
    }

    // Allocate b_reused in 1 cycle -> gets T_spec with dst_gen = 1 and live ROB slot (rob_idx=0, rob_gen=0)
    AllocBundle b_reused = AllocateOp(dut, &cycle, &next_rec_gen, 10, false, &rep, "reuse_cand");
    rep.Check(b_reused.dst_tag == spec_dst_tag, "tag_reuse: same physical tag reallocated");
    rep.Check(b_reused.dst_gen != spec_dst_gen,
              "tag_reuse: reallocated tag carries bumped generation");

    // Launch the 64-cycle DIV carrying stale dst_gen (G_old=0) on the live ROB slot
    // so u_recovery's PRF generation guard (!ren_wb_stale) must reject it!
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_DIV;
    dut->md_req_w_i = 0;
    dut->md_req_a_i = 0xBAD0BAD0BAD0BAD0ULL;
    dut->md_req_b_i = 3ULL;
    dut->md_req_rob_index_i = b_reused.rob_idx;
    dut->md_req_rob_gen_i = b_reused.rob_gen;
    dut->md_req_dst_tag_i = spec_dst_tag;
    dut->md_req_dst_gen_i = spec_dst_gen;
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;
    rep.Check(dut->md_busy_o == 1,
              "tag_reuse: stale MD_DIV is still in flight when tag is reallocated");

    // Write the legitimate new producer's value via WB source 1
    const uint64_t kGoodVal = 0x600DCAFE12345678ULL;
    dut->wb_valid_i[1] = 1;
    dut->wb_rob_index_i[1] = b_reused.rob_idx;
    dut->wb_rob_gen_i[1] = b_reused.rob_gen;
    dut->wb_tag_i[1] = b_reused.dst_tag;
    dut->wb_gen_i[1] = b_reused.dst_gen;
    dut->wb_value_valid_i[1] = 1;
    dut->wb_value_i[1] = kGoodVal;
    Tick(dut, &cycle);
    dut->wb_valid_i[1] = 0;
    Tick(dut, &cycle);

    bool ok_before = false;
    uint64_t prf_before = ReadPrf(dut, &cycle, b_reused.dst_tag, b_reused.dst_gen, &ok_before);
    rep.Check(ok_before && prf_before == kGoodVal,
              "tag_reuse: new generation value written to PRF before stale MD finishes");

    uint32_t wr_before_stale = dut->wb_wr_ctr_o;
    uint32_t stale_before = dut->wb_stale_ctr_o;
    uint32_t rob_stale_before = dut->wb_rob_stale_ctr_o;

    // Let the in-flight stale DIV finish and reach u_wb
    int wait_c = 0;
    while (dut->md_busy_o != 0 && wait_c < 80) {
      Tick(dut, &cycle);
      ++wait_c;
    }
    Tick(dut, &cycle);
    Tick(dut, &cycle);

    rep.Check(dut->wb_wr_ctr_o == wr_before_stale,
              "tag_reuse: late stale MD completion did NOT write PRF");
    rep.Check((dut->wb_stale_ctr_o > stale_before) ||
                  (dut->wb_rob_stale_ctr_o > rob_stale_before),
              "tag_reuse: stale MD completion counted as stale");

    bool ok_after = false;
    uint64_t prf_after = ReadPrf(dut, &cycle, b_reused.dst_tag, b_reused.dst_gen, &ok_after);
    rep.Check(ok_after && prf_after == kGoodVal,
              "tag_reuse: PRF[T] value and generation intact after stale MD completion");
  }

  // ---------------------------------------------------------------------------
  // Phase 5: Warm reset and ownership reconfiguration during in-flight DIV
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);

    uint32_t init_gen = dut->owner_gen_o;
    dut->owner_uop_new_i = 1;
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_DIV;
    dut->md_req_a_i = 987654321ULL;
    dut->md_req_b_i = 12345ULL;
    dut->md_req_dst_tag_i = 32;
    dut->md_req_dst_gen_i = 1;
    Tick(dut, &cycle);
    dut->owner_uop_new_i = 0;
    dut->md_req_valid_i = 0;

    // Request ownership transition while DIV is iterating
    dut->owner_ctrl_valid_i = 1;
    dut->owner_ctrl_seq_i = 1;
    Tick(dut, &cycle);
    dut->owner_ctrl_valid_i = 0;

    for (int c = 0; c < 40; ++c) {
      Tick(dut, &cycle);
      rep.Check(dut->owner_gen_o == init_gen && dut->owner_state_o == 2,
                "reconfig_during_md: owner stays in S_DRAIN while DIV in flight");
    }

    while (dut->md_wb_valid_o == 0) {
      Tick(dut, &cycle);
    }
    dut->owner_uop_done_i = 1;
    Tick(dut, &cycle);
    dut->owner_uop_done_i = 0;
    dut->owner_ack_valid_i = 1;
    Tick(dut, &cycle);
    Tick(dut, &cycle);
    dut->owner_ack_valid_i = 0;
    Tick(dut, &cycle);
    rep.Check(dut->owner_gen_o == init_gen + 1,
              "reconfig_during_md: owner publishes new epoch only after DIV drains");

    // Warm reset mid-divide check
    dut->md_req_valid_i = 1;
    dut->md_req_op_i = MD_REM;
    dut->md_req_a_i = 0x123456789ULL;
    dut->md_req_b_i = 77ULL;
    Tick(dut, &cycle);
    dut->md_req_valid_i = 0;
    for (int c = 0; c < 15; ++c) Tick(dut, &cycle);
    rep.Check(dut->md_busy_o == 1, "warm_rst: busy before reset");
    ResetDut(dut, &cycle);
    rep.Check(dut->md_busy_o == 0 && dut->md_req_ready_o == 1 && dut->md_wb_valid_o == 0,
              "warm_rst: clean idle state after warm reset");
  }

  // ---------------------------------------------------------------------------
  // Phase 6: Seeded randomized stress (64 operations)
  // ---------------------------------------------------------------------------
  {
    ResetDut(dut, &cycle);
    next_rec_gen = 1;
    uint64_t rng = opts.seed ? opts.seed : 0xA5A5F00DCAFE1234ULL;
    auto next_u64 = [&]() {
      rng ^= rng << 13;
      rng ^= rng >> 7;
      rng ^= rng << 17;
      return rng;
    };

    for (int iter = 0; iter < 64; ++iter) {
      uint8_t op = static_cast<uint8_t>(next_u64() & 7ULL);
      bool is_w = (op == MD_MUL || op >= MD_DIV) ? ((next_u64() & 1ULL) != 0) : false;
      uint64_t a = next_u64();
      uint64_t b = (next_u64() % 8 == 0) ? 0ULL : next_u64();
      bool do_mid_flush = (iter % 9 == 4);

      uint8_t rd = static_cast<uint8_t>((iter % 30) + 1);
      AllocBundle bundle = AllocateOp(dut, &cycle, &next_rec_gen, rd, false, &rep, "rand_md");

      dut->md_req_valid_i = 1;
      dut->md_req_op_i = op;
      dut->md_req_w_i = is_w ? 1 : 0;
      dut->md_req_a_i = a;
      dut->md_req_b_i = b;
      dut->md_req_rob_index_i = bundle.rob_idx;
      dut->md_req_rob_gen_i = bundle.rob_gen;
      dut->md_req_dst_tag_i = bundle.dst_tag;
      dut->md_req_dst_gen_i = bundle.dst_gen;
      Tick(dut, &cycle);
      dut->md_req_valid_i = 0;

      if (do_mid_flush) {
        int kill_step = (op >= MD_DIV) ? static_cast<int>((next_u64() % 40) + 2) : 1;
        for (int s = 0; s < kill_step; ++s) Tick(dut, &cycle);
        dut->md_flush_i = 1;
        dut->rob_flush_valid_i = 1;
        dut->rec_redirect0_valid_i = 1;
        dut->rec_redirect0_is_fault_i = 1;
        dut->rec_redirect0_rob_gen_i = bundle.rec_gen;
        Tick(dut, &cycle);
        dut->md_flush_i = 0;
        dut->rob_flush_valid_i = 0;
        dut->rec_redirect0_valid_i = 0;
        dut->rec_redirect0_is_fault_i = 0;
        dut->eval();
        rep.Check(dut->md_busy_o == 0 && dut->md_req_ready_o == 1,
                  "rand_md: mid_flush returns to ready");
      } else {
        while (dut->md_wb_valid_o == 0) {
          Tick(dut, &cycle);
        }
        uint64_t exp = RefMdCalc(op, is_w, a, b);
        rep.Check(dut->md_wb_value_o == exp, "rand_md: result matches oracle");
        Tick(dut, &cycle);
        Tick(dut, &cycle);

        bool gen_ok = false;
        uint64_t prf_v = ReadPrf(dut, &cycle, bundle.dst_tag, bundle.dst_gen, &gen_ok);
        rep.Check(gen_ok && prf_v == exp, "rand_md: PRF matches oracle");

        dut->rob_retire_req0_i = 1;
        dut->rec_commit_valid_i = 1;
        dut->rec_commit_rd_i = rd;
        dut->rec_commit_tag_i = bundle.dst_tag;
        dut->rec_commit_gen_i = bundle.dst_gen;
        dut->rec_rob_retire_i = 1;
        Tick(dut, &cycle);
        dut->rob_retire_req0_i = 0;
        dut->rec_commit_valid_i = 0;
        dut->rec_rob_retire_i = 0;
      }
    }
  }

  delete dut;
  std::ostringstream detail;
  detail << "directed=32 random=64 checks=" << rep.checks()
         << " failures=" << rep.failures() << " cycles=" << cycle;
  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  return rep.Finish(verdict, detail.str());
}
