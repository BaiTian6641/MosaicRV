// ============================================================================
// tb_v045_amo_atomicity.cpp -- CASE=amo.v045_acceptance (V-045)
//
// P1 stage acceptance test for RV64A AMO operations (all 9 ops x .W/.D widths),
// signed/unsigned comparison boundaries, .W sign-extension and lane isolation,
// misaligned and access-fault suppression of memory side effects, aq/rl 4
// combinations, and RMW atomicity against a competing agent write.
// ============================================================================

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_stage_g2_tb.h"
#include "stage_g2_common.h"

namespace {

using namespace mosaic_g2;

uint32_t ref_amo_w(uint8_t op, uint32_t old_v, uint32_t rhs) {
  switch (op) {
    case AMO_ADD:  return old_v + rhs;
    case AMO_SWAP: return rhs;
    case AMO_XOR:  return old_v ^ rhs;
    case AMO_AND:  return old_v & rhs;
    case AMO_OR:   return old_v | rhs;
    case AMO_MIN:  return (static_cast<int32_t>(old_v) < static_cast<int32_t>(rhs)) ? old_v : rhs;
    case AMO_MAX:  return (static_cast<int32_t>(old_v) > static_cast<int32_t>(rhs)) ? old_v : rhs;
    case AMO_MINU: return (old_v < rhs) ? old_v : rhs;
    case AMO_MAXU: return (old_v > rhs) ? old_v : rhs;
    default:       return old_v;
  }
}

uint64_t ref_amo_d(uint8_t op, uint64_t old_v, uint64_t rhs) {
  switch (op) {
    case AMO_ADD:  return old_v + rhs;
    case AMO_SWAP: return rhs;
    case AMO_XOR:  return old_v ^ rhs;
    case AMO_AND:  return old_v & rhs;
    case AMO_OR:   return old_v | rhs;
    case AMO_MIN:  return (static_cast<int64_t>(old_v) < static_cast<int64_t>(rhs)) ? old_v : rhs;
    case AMO_MAX:  return (static_cast<int64_t>(old_v) > static_cast<int64_t>(rhs)) ? old_v : rhs;
    case AMO_MINU: return (old_v < rhs) ? old_v : rhs;
    case AMO_MAXU: return (old_v > rhs) ? old_v : rhs;
    default:       return old_v;
  }
}

constexpr uint32_t enc_amo(uint8_t funct5, bool aq, bool rl, uint8_t rs2,
                           uint8_t rs1, uint8_t funct3, uint8_t rd) {
  return (static_cast<uint32_t>(funct5 & 31U) << 27) |
         (static_cast<uint32_t>(aq ? 1U : 0U) << 26) |
         (static_cast<uint32_t>(rl ? 1U : 0U) << 25) |
         (static_cast<uint32_t>(rs2 & 31U) << 20) |
         (static_cast<uint32_t>(rs1 & 31U) << 15) |
         (static_cast<uint32_t>(funct3 & 7U) << 12) |
         (static_cast<uint32_t>(rd & 31U) << 7) | 0x2FU;
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt = mosaic::parse_args(argc, argv);
  StageG2Env env;
  env.reset_dut();

  std::string fail_reason;
  auto fail = [&](const std::string& msg) {
    if (fail_reason.empty()) fail_reason = msg;
  };

  uint32_t total_amo_ops = 0;

  // ==========================================================================
  // Phase 1: Decoder verification of all 9 AMO ops x W/D x 4 aq/rl combinations
  // ==========================================================================
  const uint8_t funct5_table[9] = {
      0x00,  // AMO_ADD
      0x01,  // AMO_SWAP
      0x04,  // AMO_XOR
      0x0C,  // AMO_AND
      0x08,  // AMO_OR
      0x10,  // AMO_MIN
      0x14,  // AMO_MAX
      0x18,  // AMO_MINU
      0x1C   // AMO_MAXU
  };

  for (uint8_t op = 0; op < 9 && fail_reason.empty(); ++op) {
    for (int is_d = 0; is_d <= 1 && fail_reason.empty(); ++is_d) {
      for (int aq = 0; aq <= 1 && fail_reason.empty(); ++aq) {
        for (int rl = 0; rl <= 1 && fail_reason.empty(); ++rl) {
          const uint8_t f3 = is_d ? 3U : 2U;
          const uint32_t insn = enc_amo(funct5_table[op], aq != 0, rl != 0, 6, 5, f3, 7);
          env.dut->dec_from_fetch_i = 0;
          env.dut->dec_insn_i = insn;
          env.dut->dec_insn16_i = 0;
          env.eval();

          if (env.dut->dec_illegal_o || env.dut->dec_mem_kind_o != 3 /* MEM_AMO */ ||
              env.dut->dec_amo_op_o != op ||
              env.dut->dec_mem_size_o != (is_d ? SZ_DBL : SZ_WORD) ||
              (env.dut->dec_amo_aq_o != 0) != (aq != 0) ||
              (env.dut->dec_amo_rl_o != 0) != (rl != 0)) {
            fail("V-045 Phase 1: AMO decoder mismatch on op/width/aq/rl");
          }
        }
      }
    }
  }

  // ==========================================================================
  // Phase 2: All 9 AMO ops x .W (lanes 0 and 4) and .D signed/unsigned boundary
  //          matrix through both mosaic_amo_alu and mosaic_lsu_endpoint
  // ==========================================================================
  struct Pair32 {
    uint32_t mem_v;
    uint32_t arg_v;
  };
  const std::vector<Pair32> vec32 = {
      {0x80000000U, 0x7FFFFFFFU},
      {0x7FFFFFFFU, 0x80000000U},
      {0xFFFFFFFFU, 0x00000001U},
      {0x00000000U, 0xFFFFFFFFU},
      {0x12345678U, 0x9ABCDEF0U},
  };

  uint32_t txn_id = 1;
  for (uint8_t op = 0; op < 9 && fail_reason.empty(); ++op) {
    for (const auto& p : vec32) {
      for (int hi_lane = 0; hi_lane <= 1 && fail_reason.empty(); ++hi_lane) {
        const uint64_t addr = 0x10000ULL + (hi_lane ? 4ULL : 0ULL);
        const uint64_t canary = 0xCAFEBABE00000000ULL;
        const uint64_t init_dw = hi_lane
            ? ((static_cast<uint64_t>(p.mem_v) << 32) | 0xDEADBEEFULL)
            : (canary | static_cast<uint64_t>(p.mem_v));
        env.write_phys_u64(0x10000ULL, init_dw, 0xFF);

        // Check standalone combinational mosaic_amo_alu first
        env.dut->amo_op_i = op;
        env.dut->amo_size_i = SZ_WORD;
        env.dut->amo_lane_i = hi_lane ? 4 : 0;
        env.dut->amo_old_win_i = init_dw;
        env.dut->amo_operand_i = p.arg_v;
        env.eval();

        const uint32_t exp_new32 = ref_amo_w(op, p.mem_v, p.arg_v);
        const uint64_t exp_dw = hi_lane
            ? ((static_cast<uint64_t>(exp_new32) << 32) | 0xDEADBEEFULL)
            : (canary | static_cast<uint64_t>(exp_new32));
        if (env.dut->amo_new_win_o != exp_dw) {
          fail("V-045 Phase 2: standalone mosaic_amo_alu .W mismatch");
          break;
        }

        // Execute through mosaic_lsu_endpoint with competing_agent_during_rmw=true
        const bool aq = (op & 1U) != 0;
        const bool rl = (op & 2U) != 0;
        const LsuOutcome out = env.lsu_exec(
            txn_id++, /*we=*/false, addr, 0, SZ_WORD, /*is_signed=*/true,
            /*store_data=*/0xABCD000000000000ULL | p.arg_v, /*is_dev=*/false,
            /*is_amo=*/true, op, aq, rl, /*is_lr=*/false, /*is_sc=*/false,
            /*pmp_deny=*/false, addr, /*competing_agent_during_rmw=*/true,
            /*competing_val=*/0xbad0bad0bad0bad0ULL);
        ++total_amo_ops;

        const uint64_t exp_rd = static_cast<uint64_t>(
            static_cast<int64_t>(static_cast<int32_t>(p.mem_v)));
        if (!out.ok || out.fault || out.data != exp_rd) {
          std::ostringstream oss;
          oss << "V-045 Phase 2: AMO.W op=" << int(op) << " returned 0x"
              << std::hex << out.data << " expected sign-extended 0x" << exp_rd;
          fail(oss.str());
          break;
        }
        if (out.idle_between_beats || out.read_beats != 1 || out.write_beats != 1) {
          fail("V-045 Phase 2: AMO.W lost RMW serialization / split across beats");
          break;
        }
        if (!out.saw_amo_attr || out.saw_amo_op != op ||
            out.saw_aq != aq || out.saw_rl != rl) {
          fail("V-045 Phase 2: AMO.W downstream aq/rl/amo_op attribute mismatch");
          break;
        }
        if (env.read_phys_u64(0x10000ULL) != exp_dw) {
          fail("V-045 Phase 2: AMO.W memory writeback or lane isolation mismatch");
          break;
        }
      }
    }
  }

  // 64-bit AMO*.D across all 9 ops and all 4 aq/rl combinations
  struct Pair64 {
    uint64_t mem_v;
    uint64_t arg_v;
  };
  const std::vector<Pair64> vec64 = {
      {0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL},
      {0x7FFFFFFFFFFFFFFFULL, 0x8000000000000000ULL},
      {0xFFFFFFFFFFFFFFFFULL, 0x0000000000000001ULL},
      {0x0000000000000000ULL, 0xFFFFFFFFFFFFFFFFULL},
  };

  for (uint8_t op = 0; op < 9 && fail_reason.empty(); ++op) {
    for (size_t i = 0; i < vec64.size() && fail_reason.empty(); ++i) {
      const auto& p = vec64[i];
      const uint64_t addr = 0x10080ULL;
      env.write_phys_u64(addr, p.mem_v, 0xFF);
      const bool aq = (i & 1U) != 0;
      const bool rl = (i & 2U) != 0;

      const LsuOutcome out = env.lsu_exec(
          txn_id++, /*we=*/false, addr, 0, SZ_DBL, /*is_signed=*/false,
          p.arg_v, /*is_dev=*/false, /*is_amo=*/true, op, aq, rl,
          /*is_lr=*/false, /*is_sc=*/false, /*pmp_deny=*/false, addr,
          /*competing_agent_during_rmw=*/true, 0x1111222233334444ULL);
      ++total_amo_ops;

      const uint64_t exp_new64 = ref_amo_d(op, p.mem_v, p.arg_v);
      if (!out.ok || out.fault || out.data != p.mem_v ||
          out.idle_between_beats || out.read_beats != 1 || out.write_beats != 1 ||
          !out.saw_amo_attr || out.saw_aq != aq || out.saw_rl != rl ||
          env.read_phys_u64(addr) != exp_new64) {
        fail("V-045 Phase 2: AMO.D result, atomicity, or aq/rl mismatch");
        break;
      }
    }
  }

  // ==========================================================================
  // Phase 3: Misaligned AMO & Access-Fault AMO (zero memory mutation)
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t aligned_addr = 0x10100ULL;
    const uint64_t sentinel = 0x55AA55AA55AA55AAULL;
    env.write_phys_u64(aligned_addr, sentinel, 0xFF);

    // Misaligned AMO.W at +2
    const LsuOutcome mis_w = env.lsu_exec(
        txn_id++, false, aligned_addr + 2ULL, 0, SZ_WORD, true, 99ULL,
        false, true, AMO_ADD, true, true, false, false);
    if (!mis_w.ok || !mis_w.fault || mis_w.cause != EXC_STORE_MISALIGNED ||
        mis_w.tval != aligned_addr + 2ULL || mis_w.mem_beats != 0 ||
        env.read_phys_u64(aligned_addr) != sentinel) {
      fail("V-045 Phase 3: misaligned AMO.W must fault with EXC_STORE_MISALIGNED and 0 mem beats");
    }

    // Misaligned AMO.D at +4
    const LsuOutcome mis_d = env.lsu_exec(
        txn_id++, false, aligned_addr + 4ULL, 0, SZ_DBL, false, 99ULL,
        false, true, AMO_SWAP, true, true, false, false);
    if (!mis_d.ok || !mis_d.fault || mis_d.cause != EXC_STORE_MISALIGNED ||
        mis_d.tval != aligned_addr + 4ULL || mis_d.mem_beats != 0 ||
        env.read_phys_u64(aligned_addr) != sentinel) {
      fail("V-045 Phase 3: misaligned AMO.D must fault with EXC_STORE_MISALIGNED and 0 mem beats");
    }

    // PMP-denied AMO.D
    const LsuOutcome pmp_f = env.lsu_exec(
        txn_id++, false, aligned_addr, 0, SZ_DBL, false, 99ULL,
        false, true, AMO_ADD, false, false, false, false, /*pmp_deny=*/true);
    if (!pmp_f.ok || !pmp_f.fault || pmp_f.cause != EXC_STORE_ACCESS ||
        pmp_f.mem_beats != 0 || env.read_phys_u64(aligned_addr) != sentinel) {
      fail("V-045 Phase 3: PMP-denied AMO must fault with EXC_STORE_ACCESS and 0 mem beats");
    }

    // Downstream bus access fault on AMO read beat
    const uint64_t fault_addr = 0x90000ULL;
    env.fault_paddrs.insert(fault_addr);
    const LsuOutcome bus_f = env.lsu_exec(
        txn_id++, false, fault_addr, 0, SZ_DBL, false, 99ULL,
        false, true, AMO_ADD, false, false, false, false);
    if (!bus_f.ok || !bus_f.fault || bus_f.cause != EXC_STORE_ACCESS ||
        bus_f.tval != fault_addr || env.read_phys_u64(fault_addr) != 0ULL) {
      fail("V-045 Phase 3: bus-faulting AMO must report EXC_STORE_ACCESS and not mutate memory");
    }
  }

  mosaic::ResultRecord rec;
  rec.case_name = "amo.v045_acceptance";
  rec.task = "V-045";
  rec.passed = fail_reason.empty();
  rec.cycles = env.cycle;
  rec.seed = opt.seed;
  rec.failure_reason = fail_reason;
  rec.metrics["amo_rmw_transactions"] = std::to_string(total_amo_ops);
  mosaic::write_result_json(opt.out_dir, rec);

  if (!rec.passed) {
    std::cerr << "FAIL [amo.v045_acceptance]: " << fail_reason << "\n";
    return 1;
  }
  return 0;
}
