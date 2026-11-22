// ============================================================================
// tb_v049_tlb_shootdown.cpp -- CASE=tlb.v049_acceptance (V-049)
//
// P1 stage acceptance test for TLB hit/miss behavior, all 4 SFENCE.VMA rs1/rs2
// forms, G=1 global mappings, ASID isolation/reuse, D=0 store fault on cached
// clean entry, satp flush, late PTW response cancellation across SFENCE.VMA,
// and software-synchronized multi-hart TLB shootdown across u_tlb0 and u_tlb1.
// ============================================================================

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>

#include "Vmosaic_stage_g2_tb.h"
#include "stage_g2_common.h"

namespace {

using namespace mosaic_g2;

void map_4k_page(StageG2Env& env, uint64_t root_ppn, uint64_t l1_ppn,
                 uint64_t l0_ppn, uint64_t va, uint64_t leaf_ppn,
                 uint64_t flags) {
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  env.write_phys_u64((root_ppn << 12) + vpn2 * 8ULL, (l1_ppn << 10) | PTE_V);
  env.write_phys_u64((l1_ppn << 12) + vpn1 * 8ULL,   (l0_ppn << 10) | PTE_V);
  env.write_phys_u64((l0_ppn << 12) + vpn0 * 8ULL,   (leaf_ppn << 10) | flags);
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

  const uint64_t root_asid1 = 0x10ULL;
  const uint64_t l1_asid1   = 0x11ULL;
  const uint64_t l0_asid1   = 0x12ULL;

  const uint64_t root_asid2 = 0x20ULL;
  const uint64_t l1_asid2   = 0x21ULL;
  const uint64_t l0_asid2   = 0x22ULL;

  const uint64_t rwx_ad = PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D;

  // ==========================================================================
  // Phase 1: PTE Change Without vs With SFENCE.VMA
  // ==========================================================================
  const uint64_t va_a = 0x1000ULL;
  const uint64_t va_b = 0x2000ULL;
  const uint64_t va_g = 0x3000ULL;

  map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_a, 0x301ULL, rwx_ad);
  map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_b, 0x302ULL, rwx_ad);
  map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_g, 0x500ULL, rwx_ad | PTE_G);
  map_4k_page(env, root_asid2, l1_asid2, l0_asid2, va_a, 0x401ULL, rwx_ad);

  // Cold miss on va_a (ASID 1) -> installs 0x301
  const WalkOutcome m1 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
  if (!m1.ok || m1.fault || m1.pa != 0x301000ULL || m1.pte_reads != 3) {
    fail("V-049 Phase 1: initial cold walk on va_a failed");
  }
  // Warm hit on va_a (ASID 1) -> 0 PTE reads
  const WalkOutcome h1 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
  if (!h1.ok || h1.fault || !h1.hit || h1.pa != 0x301000ULL || h1.pte_reads != 0) {
    fail("V-049 Phase 1: warm TLB lookup on va_a did not hit");
  }

  // Modify PTE for va_a in RAM to 0x399 WITHOUT SFENCE.VMA -> TLB still returns cached 0x301
  map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_a, 0x399ULL, rwx_ad);
  const WalkOutcome stale_hit = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
  if (!stale_hit.ok || !stale_hit.hit || stale_hit.pa != 0x301000ULL || stale_hit.pte_reads != 0) {
    fail("V-049 Phase 1: without SFENCE.VMA, TLB should still return cached translation");
  }

  // Issue SFENCE.VMA (va=va_a, asid=1) -> next lookup must re-walk and observe 0x399!
  env.tlb0_sfence(/*has_va=*/true, va_a, /*has_asid=*/true, 1);
  const WalkOutcome after_sfence = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
  if (!after_sfence.ok || after_sfence.fault || after_sfence.pa != 0x399000ULL ||
      after_sfence.pte_reads != 3) {
    fail("V-049 Phase 1: SFENCE.VMA failed to invalidate stale TLB entry");
  }

  // ==========================================================================
  // Phase 2: All 4 SFENCE.VMA rs1/rs2 Combinations + G=1 Global + ASID Isolation
  // ==========================================================================
  if (fail_reason.empty()) {
    // Populate TLB with (va_a, ASID 1)=0x399, (va_b, ASID 1)=0x302,
    // (va_a, ASID 2)=0x401, and global (va_g, G=1)=0x500
    env.tlb0_translate(va_b, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    env.tlb0_translate(va_g, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid2, 2);

    // Verify ASID isolation and G=1 global hit across ASIDs (0 PTE reads)
    const WalkOutcome hit_a1 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    const WalkOutcome hit_a2 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid2, 2);
    const WalkOutcome hit_g2 = env.tlb0_translate(va_g, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid2, 2);
    if (!hit_a1.hit || hit_a1.pa != 0x399000ULL ||
        !hit_a2.hit || hit_a2.pa != 0x401000ULL ||
        !hit_g2.hit || hit_g2.pa != 0x500000ULL ||
        hit_a1.pte_reads != 0 || hit_a2.pte_reads != 0 || hit_g2.pte_reads != 0) {
      fail("V-049 Phase 2: ASID isolation or G=1 global cross-ASID hit failed");
    }

    // 2a. Form (rs1=va_a, rs2=asid 1): invalidates ONLY (va_a, ASID 1).
    // (va_b, ASID 1), (va_a, ASID 2), and (va_g, G=1) must remain cached!
    env.tlb0_sfence(/*has_va=*/true, va_a, /*has_asid=*/true, 1);
    const WalkOutcome chk_b1 = env.tlb0_translate(va_b, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    const WalkOutcome chk_a2 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid2, 2);
    const WalkOutcome chk_g  = env.tlb0_translate(va_g, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    const WalkOutcome chk_a1 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!chk_b1.hit || chk_b1.pte_reads != 0 ||
        !chk_a2.hit || chk_a2.pte_reads != 0 ||
        !chk_g.hit  || chk_g.pte_reads != 0 ||
        chk_a1.pte_reads == 0) {
      fail("V-049 Phase 2a: SFENCE.VMA(va_a, asid=1) selectivity failed");
    }

    // 2b. Form (rs1=x0, rs2=asid 1): invalidates all non-global entries of ASID 1,
    // preserving ASID 2 and G=1 global entry!
    env.tlb0_sfence(/*has_va=*/false, 0, /*has_asid=*/true, 1);
    const WalkOutcome chk2_a2 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid2, 2);
    const WalkOutcome chk2_g  = env.tlb0_translate(va_g, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    const WalkOutcome chk2_b1 = env.tlb0_translate(va_b, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!chk2_a2.hit || chk2_a2.pte_reads != 0 ||
        !chk2_g.hit  || chk2_g.pte_reads != 0 ||
        chk2_b1.pte_reads == 0) {
      fail("V-049 Phase 2b: SFENCE.VMA(x0, asid=1) failed to preserve G=1/ASID 2 or flush ASID 1");
    }

    // 2c. Form (rs1=va_g, rs2=x0): invalidates va_g across ALL ASIDs including G=1!
    env.tlb0_sfence(/*has_va=*/true, va_g, /*has_asid=*/false, 0);
    const WalkOutcome chk3_g = env.tlb0_translate(va_g, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (chk3_g.pte_reads == 0) {
      fail("V-049 Phase 2c: SFENCE.VMA(va_g, x0) failed to invalidate G=1 entry");
    }

    // 2d. Form (rs1=x0, rs2=x0): full flush of all entries!
    env.tlb0_sfence(/*has_va=*/false, 0, /*has_asid=*/false, 0);
    const WalkOutcome chk4_a2 = env.tlb0_translate(va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid2, 2);
    const WalkOutcome chk4_g  = env.tlb0_translate(va_g, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (chk4_a2.pte_reads == 0 || chk4_g.pte_reads == 0) {
      fail("V-049 Phase 2d: SFENCE.VMA(x0, x0) failed to flush all TLB entries");
    }
  }

  // ==========================================================================
  // Phase 3: Cached D=0 Store Fault & satp Write Flush
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t va_clean = 0x5000ULL;
    // Map with R=1, W=1, A=1, D=0
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_clean, 0x555ULL,
                PTE_V | PTE_R | PTE_W | PTE_A);
    // Load succeeds and installs D=0 entry in TLB
    const WalkOutcome ld_clean = env.tlb0_translate(
        va_clean, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    // Store to cached D=0 entry MUST fault with EXC_STORE_PAGE (15)!
    const WalkOutcome st_clean = env.tlb0_translate(
        va_clean, XL_STORE, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (ld_clean.fault || !st_clean.fault || st_clean.cause != EXC_STORE_PAGE) {
      fail("V-049 Phase 3a: store to cached D=0 TLB entry must fault with EXC_STORE_PAGE");
    }

    // Test satp_write_i flush
    const uint32_t satp_flushes_before = env.dut->o_tlb0_satp_flush_ctr_o;
    env.dut->tlb0_satp_write_i = 1;
    env.tick();
    env.dut->tlb0_satp_write_i = 0;
    env.eval();
    const WalkOutcome after_satp = env.tlb0_translate(
        va_clean, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (env.dut->o_tlb0_satp_flush_ctr_o <= satp_flushes_before ||
        after_satp.pte_reads == 0) {
      fail("V-049 Phase 3b: satp_write_i failed to flush TLB");
    }
  }

  // ==========================================================================
  // Phase 4: Walk Cancellation (4a) & Late PTW Response Across SFENCE.VMA (4b)
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t va_cancel = 0x6000ULL;
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_cancel, 0x600ULL, rwx_ad);

    // 4a. Start a walk on va_cancel, hold PTE response mid-walk, and pulse xl_cancel_i
    const uint32_t cancel_before = env.dut->o_tlb0_cancel_ctr_o;
    env.hold_tlb0_pte_rsp = true;
    env.dut->tlb0_xl_va_i = va_cancel;
    env.dut->tlb0_xl_kind_i = XL_LOAD;
    env.dut->tlb0_xl_priv_i = PRIV_S;
    env.dut->tlb0_xl_mode_i = SATP_MODE_SV39;
    env.dut->tlb0_xl_ppn_i = root_asid1;
    env.dut->tlb0_xl_asid_i = 1;
    env.dut->tlb0_xl_valid_i = 1;
    env.tick();
    env.dut->tlb0_xl_valid_i = 0;
    env.tick();

    // Cancel the in-flight walk (e.g. speculative load squashed)
    env.dut->tlb0_xl_cancel_i = 1;
    env.tick();
    env.dut->tlb0_xl_cancel_i = 0;

    // Release held PTE response; if cancel was ignored, the walk will finish and
    // install 0x600 into the TLB!
    env.hold_tlb0_pte_rsp = false;
    for (int i = 0; i < 12; ++i) {
      env.tick();
    }

    // Now update the PTE in RAM to 0x601 without SFENCE.VMA: because the prior
    // walk was cancelled and never installed, translating va_cancel must MISS
    // and walk 0x601!
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_cancel, 0x601ULL, rwx_ad);
    const WalkOutcome post_cancel = env.tlb0_translate(
        va_cancel, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (env.dut->o_tlb0_cancel_ctr_o <= cancel_before ||
        !post_cancel.ok || post_cancel.fault || post_cancel.hit ||
        post_cancel.pa != 0x601000ULL || post_cancel.pte_reads != 3) {
      fail("V-049 Phase 4a: cancelled PTW walk was not aborted or installed an entry");
    }

    // 4b. Late PTW response across SFENCE.VMA (generation bump drops stale walk)
    const uint64_t va_late = 0x8000ULL;
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_late, 0x680ULL, rwx_ad);
    const uint32_t stale_before = env.dut->o_tlb0_stale_ctr_o;

    env.hold_tlb0_pte_rsp = true;
    env.dut->tlb0_xl_va_i = va_late;
    env.dut->tlb0_xl_kind_i = XL_LOAD;
    env.dut->tlb0_xl_priv_i = PRIV_S;
    env.dut->tlb0_xl_mode_i = SATP_MODE_SV39;
    env.dut->tlb0_xl_ppn_i = root_asid1;
    env.dut->tlb0_xl_asid_i = 1;
    env.dut->tlb0_xl_valid_i = 1;
    env.tick();
    env.dut->tlb0_xl_valid_i = 0;
    env.tick();

    // Issue SFENCE.VMA while walk is in flight (bumps gen_q)
    env.dut->tlb0_sfence_valid_i = 1;
    env.dut->tlb0_sfence_has_va_i = 0;
    env.dut->tlb0_sfence_has_asid_i = 0;
    env.tick();
    env.dut->tlb0_sfence_valid_i = 0;

    // Release held PTE response and let in-flight walk complete; its result must
    // be dropped from TLB installation because walk_gen_q != gen_q
    env.hold_tlb0_pte_rsp = false;
    for (int i = 0; i < 12; ++i) {
      env.tick();
    }
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_late, 0x681ULL, rwx_ad);
    const WalkOutcome post_sfence_walk = env.tlb0_translate(
        va_late, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (env.dut->o_tlb0_stale_ctr_o <= stale_before ||
        !post_sfence_walk.ok || post_sfence_walk.fault || post_sfence_walk.hit ||
        post_sfence_walk.pa != 0x681000ULL || post_sfence_walk.pte_reads != 3) {
      std::ostringstream oss;
      oss << "V-049 Phase 4b: cross-SFENCE late PTW walk installed stale PTE (stale_before="
          << stale_before << " stale_after=" << env.dut->o_tlb0_stale_ctr_o
          << " ok=" << post_sfence_walk.ok << " fault=" << post_sfence_walk.fault
          << " hit=" << post_sfence_walk.hit << " pa=0x" << std::hex << post_sfence_walk.pa
          << std::dec << " pte_reads=" << post_sfence_walk.pte_reads << ")";
      fail(oss.str());
    }
  }

  // ==========================================================================
  // Phase 5: Software-Synchronized Multi-Hart TLB Shootdown (u_tlb0 & u_tlb1)
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t va_shared = 0x7000ULL;
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_shared, 0x700ULL, rwx_ad);

    // Both Hart 0 (u_tlb0) and Hart 1 (u_tlb1) translate va_shared and cache 0x700
    const WalkOutcome h0_init = env.tlb0_translate(
        va_shared, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    const WalkOutcome h1_init = env.tlb1_translate(
        va_shared, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (h0_init.pa != 0x700000ULL || h1_init.pa != 0x700000ULL) {
      fail("V-049 Phase 5: initial multi-hart TLB fill failed");
    }

    // Hart 0 remaps va_shared -> 0x701, flushes its local TLB0, and sends IPI to Hart 1
    map_4k_page(env, root_asid1, l1_asid1, l0_asid1, va_shared, 0x701ULL, rwx_ad);
    env.tlb0_sfence(/*has_va=*/true, va_shared, /*has_asid=*/true, 1);

    // Before Hart 1 handles shootdown IPI, Hart 0 sees 0x701 while Hart 1 still hits 0x700
    const WalkOutcome h0_new = env.tlb0_translate(
        va_shared, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    const WalkOutcome h1_stale = env.tlb1_translate(
        va_shared, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (h0_new.pa != 0x701000ULL || !h1_stale.hit || h1_stale.pa != 0x700000ULL) {
      fail("V-049 Phase 5: pre-IPI multi-hart TLB state unexpected");
    }

    // Deliver software IPI (irq_soft_i) and execute SFENCE.VMA on Hart 1 (u_tlb1)
    env.tlb1_sfence(/*has_va=*/true, va_shared, /*has_asid=*/true, 1);
    const WalkOutcome h1_new = env.tlb1_translate(
        va_shared, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!h1_new.ok || h1_new.fault || h1_new.pa != 0x701000ULL || h1_new.pte_reads != 3) {
      fail("V-049 Phase 5: Hart 1 failed to observe updated mapping after shootdown SFENCE.VMA");
    }
  }

  // ==========================================================================
  // Phase 6: Non-Canonical Sv39 VA Must Never Hit a Warmed TLB Entry
  // ==========================================================================
  if (fail_reason.empty()) {
    env.tlb0_sfence(/*has_va=*/false, 0, /*has_asid=*/false, 0);

    // 6a. Positive canonical VA (bit 38 = 0): warm va_a, then query alias with bit 40 set.
    const WalkOutcome warm_pos = env.tlb0_translate(
        va_a, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!warm_pos.ok || warm_pos.fault || warm_pos.pa != 0x399000ULL) {
      fail("V-049 Phase 6a: failed to warm canonical TLB entry");
    }
    // Check combinational hit probe on canonical VA -> must be 1
    env.dut->tlb0_xl_va_i = va_a;
    env.dut->tlb0_xl_kind_i = XL_LOAD;
    env.dut->tlb0_xl_priv_i = PRIV_S;
    env.dut->tlb0_xl_mode_i = SATP_MODE_SV39;
    env.dut->tlb0_xl_ppn_i = root_asid1;
    env.dut->tlb0_xl_asid_i = 1;
    env.eval();
    if (env.dut->o_tlb0_hit_o != 1) {
      fail("V-049 Phase 6a: combinational hit probe missed warmed canonical VA");
    }

    // Flip bit 40 while preserving va[38:12] -> non-canonical!
    const uint64_t va_noncanon_pos = va_a ^ (1ULL << 40);
    env.dut->tlb0_xl_va_i = va_noncanon_pos;
    env.eval();
    if (env.dut->o_tlb0_hit_o != 0) {
      fail("V-049 Phase 6a: non-canonical VA alias falsely asserted combinational TLB hit");
    }
    const WalkOutcome alias_pos = env.tlb0_translate(
        va_noncanon_pos, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!alias_pos.ok || alias_pos.hit || !alias_pos.fault ||
        alias_pos.cause != EXC_LOAD_PAGE || alias_pos.tval != va_noncanon_pos ||
        alias_pos.pte_reads != 0) {
      fail("V-049 Phase 6a: non-canonical VA alias hit TLB or failed to fault cleanly");
    }

    // 6b. Negative canonical VA (bit 38 = 1): warm 1 GiB leaf at VPN[2]=0x1FF,
    //     then query alias with bit 40 cleared while preserving va[38:12].
    const uint64_t va_neg_canon = 0xFFFFFFFFC0001000ULL;
    env.write_phys_u64((root_asid1 << 12) + 0x1FFULL * 8ULL,
                       ((2ULL << 18) << 10) | rwx_ad);
    const WalkOutcome warm_neg = env.tlb0_translate(
        va_neg_canon, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!warm_neg.ok || warm_neg.fault || warm_neg.pa != ((0x80000ULL << 12) | 0x1000ULL)) {
      fail("V-049 Phase 6b: failed to warm negative canonical TLB entry");
    }
    const uint64_t va_noncanon_neg = va_neg_canon ^ (1ULL << 40);
    env.dut->tlb0_xl_va_i = va_noncanon_neg;
    env.eval();
    if (env.dut->o_tlb0_hit_o != 0) {
      fail("V-049 Phase 6b: negative non-canonical VA alias falsely asserted combinational TLB hit");
    }
    const WalkOutcome alias_neg = env.tlb0_translate(
        va_noncanon_neg, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_asid1, 1);
    if (!alias_neg.ok || alias_neg.hit || !alias_neg.fault ||
        alias_neg.cause != EXC_LOAD_PAGE || alias_neg.tval != va_noncanon_neg ||
        alias_neg.pte_reads != 0) {
      fail("V-049 Phase 6b: negative non-canonical VA alias hit TLB or failed to fault cleanly");
    }
  }

  mosaic::ResultRecord rec;
  rec.case_name = "tlb.v049_acceptance";
  rec.task = "V-049";
  rec.passed = fail_reason.empty();
  rec.cycles = env.cycle;
  rec.seed = opt.seed;
  rec.failure_reason = fail_reason;
  rec.metrics["tlb0_hits"] = std::to_string(env.dut->o_tlb0_hit_ctr_o);
  rec.metrics["tlb0_sfence_count"] = std::to_string(env.dut->o_tlb0_sfence_ctr_o);
  rec.metrics["tlb1_sfence_count"] = std::to_string(env.dut->o_tlb1_sfence_ctr_o);
  mosaic::write_result_json(opt.out_dir, rec);

  if (!rec.passed) {
    std::cerr << "FAIL [tlb.v049_acceptance]: " << fail_reason << "\n";
    return 1;
  }
  return 0;
}
