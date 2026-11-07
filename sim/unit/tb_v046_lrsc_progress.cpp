// ============================================================================
// tb_v046_lrsc_progress.cpp -- CASE=lrsc.v046_acceptance (V-046)
//
// P1 stage acceptance test for RV64A LR.W/D and SC.W/D reservation semantics,
// 8-byte physical granule precision, external coherence invalidation, partial
// byte-overlap invalidation, trap/context-switch flush, Sv39 VA-to-PA aliasing
// on the physical granule, and bounded LR/SC loop forward progress.
// ============================================================================

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>

#include "Vmosaic_stage_g2_tb.h"
#include "stage_g2_common.h"

namespace {

using namespace mosaic_g2;

constexpr uint32_t enc_lr(bool is_d, bool aq, bool rl, uint8_t rs1, uint8_t rd) {
  return (0x02U << 27) | (static_cast<uint32_t>(aq ? 1U : 0U) << 26) |
         (static_cast<uint32_t>(rl ? 1U : 0U) << 25) |
         (static_cast<uint32_t>(rs1 & 31U) << 15) |
         (static_cast<uint32_t>(is_d ? 3U : 2U) << 12) |
         (static_cast<uint32_t>(rd & 31U) << 7) | 0x2FU;
}

constexpr uint32_t enc_sc(bool is_d, bool aq, bool rl, uint8_t rs2, uint8_t rs1, uint8_t rd) {
  return (0x03U << 27) | (static_cast<uint32_t>(aq ? 1U : 0U) << 26) |
         (static_cast<uint32_t>(rl ? 1U : 0U) << 25) |
         (static_cast<uint32_t>(rs2 & 31U) << 20) |
         (static_cast<uint32_t>(rs1 & 31U) << 15) |
         (static_cast<uint32_t>(is_d ? 3U : 2U) << 12) |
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

  uint32_t txn_id = 1;

  // ==========================================================================
  // Phase 1: Decoder check + SC without prior LR + LR.W/SC.W & LR.D/SC.D
  // ==========================================================================
  env.dut->dec_from_fetch_i = 0;
  env.dut->dec_insn16_i = 0;
  env.dut->dec_insn_i = enc_lr(false, true, false, 5, 6);
  env.eval();
  if (env.dut->dec_illegal_o || !env.dut->dec_is_lr_o ||
      env.dut->dec_mem_size_o != SZ_WORD || !env.dut->dec_amo_aq_o) {
    fail("V-046 Phase 1: LR.W decoder mismatch");
  }
  env.dut->dec_insn_i = enc_sc(true, false, true, 7, 5, 6);
  env.eval();
  if (env.dut->dec_illegal_o || !env.dut->dec_is_sc_o ||
      env.dut->dec_mem_size_o != SZ_DBL || !env.dut->dec_amo_rl_o) {
    fail("V-046 Phase 1: SC.D decoder mismatch");
  }

  // 1a. SC.D without any prior LR must fail with rd=1 and 0 memory beats
  if (fail_reason.empty()) {
    const uint64_t addr = 0x20000ULL;
    env.write_phys_u64(addr, 0x1122334455667788ULL, 0xFF);
    const LsuOutcome sc0 = env.lsu_exec(
        txn_id++, true, addr, 0, SZ_DBL, false, 0x9999ULL,
        false, false, 0, false, false, false, /*is_sc=*/true);
    if (!sc0.ok || sc0.fault || sc0.data != 1ULL || sc0.mem_beats != 0 ||
        env.read_phys_u64(addr) != 0x1122334455667788ULL) {
      fail("V-046 Phase 1: SC without prior LR must return 1 and not write memory");
    }
  }

  // 1b. LR.W sign-extension + matching SC.W success + second SC.W failure
  if (fail_reason.empty()) {
    const uint64_t addr = 0x20008ULL;
    env.write_phys_u64(addr, 0xCAFEBABE80001234ULL, 0xFF);

    const LsuOutcome lr_w = env.lsu_exec(
        txn_id++, false, addr, 0, SZ_WORD, true, 0,
        false, false, 0, true, false, /*is_lr=*/true, false);
    if (!lr_w.ok || lr_w.fault || lr_w.data != 0xFFFFFFFF80001234ULL ||
        !env.dut->res_valid_o || env.dut->res_granule_o != addr) {
      fail("V-046 Phase 1: LR.W sign-extension or reservation set failed");
    }

    const LsuOutcome sc_w1 = env.lsu_exec(
        txn_id++, true, addr, 0, SZ_WORD, true, 0x0000000077778888ULL,
        false, false, 0, false, true, false, /*is_sc=*/true);
    if (!sc_w1.ok || sc_w1.fault || sc_w1.data != 0ULL ||
        sc_w1.write_beats != 1 || env.dut->res_valid_o != 0 ||
        env.read_phys_u64(addr) != 0xCAFEBABE77778888ULL) {
      fail("V-046 Phase 1: matching SC.W failed or wrote more than once");
    }

    // Back-to-back SC.W without a new LR must fail
    const LsuOutcome sc_w2 = env.lsu_exec(
        txn_id++, true, addr, 0, SZ_WORD, true, 0x0000000011112222ULL,
        false, false, 0, false, false, false, /*is_sc=*/true);
    if (!sc_w2.ok || sc_w2.fault || sc_w2.data != 1ULL || sc_w2.mem_beats != 0 ||
        env.read_phys_u64(addr) != 0xCAFEBABE77778888ULL) {
      fail("V-046 Phase 1: back-to-back SC.W must fail and leave memory unchanged");
    }
  }

  // ==========================================================================
  // Phase 2: Different-address SC, Neighboring Granule Isolation, and
  //          External / Partial-Overlap Invalidation
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t addr_a = 0x20040ULL;
    const uint64_t addr_b = 0x20048ULL;  // adjacent 8-byte granule in same 64B line
    env.write_phys_u64(addr_a, 0xAAA0ULL, 0xFF);
    env.write_phys_u64(addr_b, 0xBBB0ULL, 0xFF);

    // 2a. LR.D on addr_a, then SC.D on addr_b -> must fail and clear reservation
    env.lsu_exec(txn_id++, false, addr_a, 0, SZ_DBL, false, 0,
                 false, false, 0, false, false, true, false);
    const LsuOutcome sc_wrong = env.lsu_exec(
        txn_id++, true, addr_b, 0, SZ_DBL, false, 0xCCC0ULL,
        false, false, 0, false, false, false, true);
    if (!sc_wrong.ok || sc_wrong.data != 1ULL || sc_wrong.mem_beats != 0 ||
        env.dut->res_valid_o != 0 || env.read_phys_u64(addr_b) != 0xBBB0ULL) {
      fail("V-046 Phase 2a: SC to different granule must fail and consume reservation");
    }

    // 2b. LR.D on addr_a, external write to adjacent granule addr_b (0x20048):
    // must NOT invalidate addr_a's 8-byte granule reservation!
    env.lsu_exec(txn_id++, false, addr_a, 0, SZ_DBL, false, 0,
                 false, false, 0, false, false, true, false);
    env.dut->ext_write_valid_i = 1;
    env.dut->ext_write_addr_i = addr_b;
    env.dut->ext_write_bytes_i = 8;
    env.tick();
    env.dut->ext_write_valid_i = 0;
    env.eval();
    if (!env.dut->res_valid_o) {
      fail("V-046 Phase 2b: external write to neighboring 8B granule over-invalidated reservation");
    }
    const LsuOutcome sc_after_neigh = env.lsu_exec(
        txn_id++, true, addr_a, 0, SZ_DBL, false, 0xAAA1ULL,
        false, false, 0, false, false, false, true);
    if (!sc_after_neigh.ok || sc_after_neigh.data != 0ULL ||
        env.read_phys_u64(addr_a) != 0xAAA1ULL) {
      fail("V-046 Phase 2b: SC after neighboring-granule write should succeed");
    }

    // 2c. LR.D on addr_a, partial 1-byte external write to addr_a + 5:
    // MUST invalidate addr_a's reservation!
    env.lsu_exec(txn_id++, false, addr_a, 0, SZ_DBL, false, 0,
                 false, false, 0, false, false, true, false);
    env.dut->ext_write_valid_i = 1;
    env.dut->ext_write_addr_i = addr_a + 5ULL;
    env.dut->ext_write_bytes_i = 1;
    env.tick();
    env.dut->ext_write_valid_i = 0;
    env.eval();
    if (env.dut->res_valid_o != 0) {
      fail("V-046 Phase 2c: partial overlap external write failed to invalidate reservation");
    }
    const LsuOutcome sc_after_ext = env.lsu_exec(
        txn_id++, true, addr_a, 0, SZ_DBL, false, 0xAAA2ULL,
        false, false, 0, false, false, false, true);
    if (!sc_after_ext.ok || sc_after_ext.data != 1ULL || sc_after_ext.mem_beats != 0 ||
        env.read_phys_u64(addr_a) != 0xAAA1ULL) {
      fail("V-046 Phase 2c: SC after conflicting external write must fail");
    }
  }

  // ==========================================================================
  // Phase 3: Trap / Context-Switch Reservation Flush
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t addr = 0x20080ULL;
    env.write_phys_u64(addr, 0x5000ULL, 0xFF);
    env.lsu_exec(txn_id++, false, addr, 0, SZ_DBL, false, 0,
                 false, false, 0, false, false, true, false);
    if (!env.dut->res_valid_o) {
      fail("V-046 Phase 3: LR did not establish reservation");
    }
    // Simulate trap / MRET / SRET context switch reservation clear
    env.dut->res_flush_i = 1;
    env.tick();
    env.dut->res_flush_i = 0;
    env.eval();

    const LsuOutcome sc_after_trap = env.lsu_exec(
        txn_id++, true, addr, 0, SZ_DBL, false, 0x5001ULL,
        false, false, 0, false, false, false, true);
    if (!sc_after_trap.ok || sc_after_trap.data != 1ULL || sc_after_trap.mem_beats != 0 ||
        env.read_phys_u64(addr) != 0x5000ULL) {
      fail("V-046 Phase 3: SC after trap/context-switch flush must fail");
    }
  }

  // ==========================================================================
  // Phase 4: Sv39 VA-to-PA Aliasing on the Physical Reservation Granule
  // ==========================================================================
  // Map VA1 = 0x10000040 (VPN[1]=0x80, VPN[0]=0) and VA2 = 0x10001040
  // (VPN[1]=0x80, VPN[0]=1) to the SAME physical page PPN = 0x80 (PA = 0x80040).
  if (fail_reason.empty()) {
    const uint64_t root_ppn = 0x30ULL;
    const uint64_t l1_ppn   = 0x31ULL;
    const uint64_t l0_ppn   = 0x32ULL;
    const uint64_t leaf_ppn = 0x80ULL;
    env.write_phys_u64((root_ppn << 12) + 0 * 8, (l1_ppn << 10) | PTE_V);
    env.write_phys_u64((l1_ppn << 12) + 0x80 * 8, (l0_ppn << 10) | PTE_V);
    const uint64_t leaf_pte = (leaf_ppn << 10) | PTE_V | PTE_R | PTE_W | PTE_A | PTE_D;
    env.write_phys_u64((l0_ppn << 12) + 0 * 8, leaf_pte);  // VPN[0]=0 -> PPN 0x80
    env.write_phys_u64((l0_ppn << 12) + 1 * 8, leaf_pte);  // VPN[0]=1 -> PPN 0x80

    const uint64_t va1 = 0x10000040ULL;
    const uint64_t va2 = 0x10001040ULL;
    const WalkOutcome w1 = env.tlb0_translate(va1, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn, 1);
    const WalkOutcome w2 = env.tlb0_translate(va2, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn, 1);
    if (!w1.ok || w1.fault || !w2.ok || w2.fault || w1.pa != 0x80040ULL || w2.pa != 0x80040ULL) {
      fail("V-046 Phase 4: aliased VAs did not translate to identical PA 0x80040");
    } else {
      env.write_phys_u64(w1.pa, 0x42ULL, 0xFF);
      // LR.D via VA1 (translated to w1.pa)
      env.lsu_exec(txn_id++, false, w1.pa, 0, SZ_DBL, false, 0,
                   false, false, 0, false, false, true, false, false, va1);
      // Store via aliased VA2 (translated to w2.pa) invalidates the physical reservation
      env.lsu_exec(txn_id++, true, w2.pa, 0, SZ_BYTE, false, 0x99ULL,
                   false, false, 0, false, false, false, false, false, va2);
      // Subsequent SC.D via VA1 must fail because VA2 wrote to the same physical granule!
      const LsuOutcome sc_alias = env.lsu_exec(
          txn_id++, true, w1.pa, 0, SZ_DBL, false, 0x100ULL,
          false, false, 0, false, false, false, true, false, va1);
      if (!sc_alias.ok || sc_alias.data != 1ULL || sc_alias.mem_beats != 0) {
        fail("V-046 Phase 4: store via aliased VA2 failed to invalidate LR on VA1");
      }
    }
  }

  // ==========================================================================
  // Phase 5: Bounded LR/SC Loop Forward Progress (16 atomic increments)
  // ==========================================================================
  uint32_t total_retries = 0;
  if (fail_reason.empty()) {
    const uint64_t counter_pa = 0x20100ULL;
    env.write_phys_u64(counter_pa, 0ULL, 0xFF);

    for (uint32_t iter = 0; iter < 16 && fail_reason.empty(); ++iter) {
      bool injected_conflict_this_iter = false;
      bool committed = false;
      for (uint32_t attempt = 0; attempt < 8; ++attempt) {
        const LsuOutcome lr = env.lsu_exec(
            txn_id++, false, counter_pa, 0, SZ_DBL, false, 0,
            false, false, 0, true, false, true, false);
        if (!lr.ok || lr.fault) {
          fail("V-046 Phase 5: LR faulted in progress loop");
          break;
        }
        // Inject one transient external conflict on iterations 3 and 9
        if ((iter == 3 || iter == 9) && !injected_conflict_this_iter) {
          injected_conflict_this_iter = true;
          env.dut->ext_write_valid_i = 1;
          env.dut->ext_write_addr_i = counter_pa;
          env.dut->ext_write_bytes_i = 8;
          env.tick();
          env.dut->ext_write_valid_i = 0;
          env.eval();
        }
        const LsuOutcome sc = env.lsu_exec(
            txn_id++, true, counter_pa, 0, SZ_DBL, false, lr.data + 1ULL,
            false, false, 0, false, true, false, true);
        if (!sc.ok || sc.fault) {
          fail("V-046 Phase 5: SC faulted in progress loop");
          break;
        }
        if (sc.data == 0ULL) {
          committed = true;
          break;
        }
        ++total_retries;
      }
      if (!committed) {
        fail("V-046 Phase 5: LR/SC loop failed to make forward progress within bound");
      }
    }
    if (fail_reason.empty() &&
        (env.read_phys_u64(counter_pa) != 16ULL || total_retries != 2U)) {
      fail("V-046 Phase 5: final atomic counter != 16 or retry count != 2");
    }
  }

  mosaic::ResultRecord rec;
  rec.case_name = "lrsc.v046_acceptance";
  rec.task = "V-046";
  rec.passed = fail_reason.empty();
  rec.cycles = env.cycle;
  rec.seed = opt.seed;
  rec.failure_reason = fail_reason;
  rec.metrics["lrsc_loop_increments"] = "16";
  rec.metrics["lrsc_transient_retries"] = std::to_string(total_retries);
  mosaic::write_result_json(opt.out_dir, rec);

  if (!rec.passed) {
    std::cerr << "FAIL [lrsc.v046_acceptance]: " << fail_reason << "\n";
    return 1;
  }
  return 0;
}
