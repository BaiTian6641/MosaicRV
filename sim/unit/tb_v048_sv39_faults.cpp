// ============================================================================
// tb_v048_sv39_faults.cpp -- CASE=sv39.v048_acceptance (V-048)
//
// P1 stage acceptance test for Sv39 4 KiB / 2 MiB / 1 GiB page walks, satp
// WARL, canonical VA checks, invalid/reserved PTE and misaligned superpage
// faults, R/W/X/U permissions with SUM and MXR, Svade A=0/D=0 page faults
// without hardware PTE mutation, PTE physical access faults, cross-page
// faults, and page-fault vs PMP access-fault priority.
// ============================================================================

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>

#include "Vmosaic_stage_g2_tb.h"
#include "stage_g2_common.h"

namespace {

using namespace mosaic_g2;

constexpr uint16_t CSR_SATP = 0x180;

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt = mosaic::parse_args(argc, argv);
  StageG2Env env;
  env.reset_dut();

  std::string fail_reason;
  auto fail = [&](const std::string& msg) {
    if (fail_reason.empty()) fail_reason = msg;
  };

  // ==========================================================================
  // Phase 1: satp WARL Verification (Bare=0, Sv39=8 accepted; reserved ignored)
  // ==========================================================================
  env.csr_access(CSR_SATP, CSR_RW, (uint64_t(SATP_MODE_SV39) << 60) | (0x12ULL << 44) | 0x10ULL);
  if ((env.dut->o_satp_o >> 60) != SATP_MODE_SV39 ||
      (env.dut->o_satp_o & 0xFFFULL) != 0x10ULL) {
    fail("V-048 Phase 1: satp rejected legal Sv39 mode (8)");
  }
  // Write unsupported mode Sv48 (9) -> WARL must not accept mode 9
  env.csr_access(CSR_SATP, CSR_RW, (9ULL << 60) | 0x99ULL);
  if ((env.dut->o_satp_o >> 60) == 9ULL) {
    fail("V-048 Phase 1: satp WARL accepted unsupported mode 9");
  }
  // Write Bare (0)
  env.csr_access(CSR_SATP, CSR_RW, 0ULL);
  if ((env.dut->o_satp_o >> 60) != SATP_MODE_BARE) {
    fail("V-048 Phase 1: satp rejected Bare mode (0)");
  }

  // ==========================================================================
  // Phase 2: 4 KiB (L0), 2 MiB (L1), and 1 GiB (L2) Leaf Walks + Negative Canonical VA
  // ==========================================================================
  const uint64_t root_ppn = 0x10ULL;  // L2 table at 0x10000
  const uint64_t l1_ppn   = 0x11ULL;  // L1 table at 0x11000
  const uint64_t l0_ppn   = 0x12ULL;  // L0 table at 0x12000

  // 2a. 4 KiB leaf at VPN[2]=0, VPN[1]=0, VPN[0]=1 -> PPN = 0x200
  env.write_phys_u64((root_ppn << 12) + 0 * 8, (l1_ppn << 10) | PTE_V);
  env.write_phys_u64((l1_ppn << 12) + 0 * 8,   (l0_ppn << 10) | PTE_V);
  env.write_phys_u64((l0_ppn << 12) + 1 * 8,
                     (0x200ULL << 10) | PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);

  // 2b. 2 MiB megapage leaf at VPN[2]=0, VPN[1]=2 -> PPN = (0x400 << 9) = 0x80000 (aligned)
  env.write_phys_u64((l1_ppn << 12) + 2 * 8,
                     ((0x400ULL << 9) << 10) | PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

  // 2c. 1 GiB gigapage leaf at VPN[2]=1 -> PPN = (1ULL << 18) = 0x40000 (aligned)
  env.write_phys_u64((root_ppn << 12) + 1 * 8,
                     ((1ULL << 18) << 10) | PTE_V | PTE_R | PTE_X | PTE_A);

  // 2d. Negative canonical 1 GiB leaf at VPN[2]=0x1FF (VA 0xFFFFFFFFC0000000) -> PPN = (2ULL << 18)
  env.write_phys_u64((root_ppn << 12) + 0x1FF * 8,
                     ((2ULL << 18) << 10) | PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);

  if (fail_reason.empty()) {
    const WalkOutcome w4k = env.ptw_walk(0x0000000000001ABCULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!w4k.ok || w4k.fault || w4k.pa != 0x200ABCULL || w4k.pte_reads != 3) {
      fail("V-048 Phase 2a: 4 KiB leaf walk PA or PTE read count (expected 3) mismatch");
    }

    const WalkOutcome w2m = env.ptw_walk(0x0000000000456789ULL, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!w2m.ok || w2m.fault || w2m.pa != ((0x80000ULL << 12) | 0x56789ULL) || w2m.pte_reads != 2) {
      fail("V-048 Phase 2b: 2 MiB megapage walk PA or PTE read count (expected 2) mismatch");
    }

    const WalkOutcome w1g = env.ptw_walk(0x0000000041234567ULL, XL_FETCH, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!w1g.ok || w1g.fault || w1g.pa != ((0x40000ULL << 12) | 0x1234567ULL) || w1g.pte_reads != 1) {
      fail("V-048 Phase 2c: 1 GiB gigapage walk PA or PTE read count (expected 1) mismatch");
    }

    const WalkOutcome wneg = env.ptw_walk(0xFFFFFFFFC0001234ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!wneg.ok || wneg.fault || wneg.pa != ((0x80000ULL << 12) | 0x1234ULL) || wneg.pte_reads != 1) {
      fail("V-048 Phase 2d: negative canonical Sv39 VA walk failed");
    }
  }

  // ==========================================================================
  // Phase 3: Non-Canonical VA, Invalid/Reserved PTE, & Misaligned Superpage Faults
  // ==========================================================================
  if (fail_reason.empty()) {
    // 3a. Non-canonical VA (bit 38 = 0, bit 39 = 1 -> 0x0000008000001000)
    const WalkOutcome noncan_ld = env.ptw_walk(
        0x0000008000001000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    const WalkOutcome noncan_st = env.ptw_walk(
        0xFFFFFFBFF0001000ULL, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!noncan_ld.ok || !noncan_ld.fault || noncan_ld.cause != EXC_LOAD_PAGE ||
        noncan_ld.tval != 0x0000008000001000ULL || noncan_ld.pte_reads != 0 ||
        !noncan_st.ok || !noncan_st.fault || noncan_st.cause != EXC_STORE_PAGE) {
      fail("V-048 Phase 3a: non-canonical VA must fault immediately with 0 PTE reads");
    }

    // 3b. Invalid PTE (V=0 at VPN[0]=2)
    env.write_phys_u64((l0_ppn << 12) + 2 * 8, PTE_R | PTE_W | PTE_A | PTE_D);
    const WalkOutcome inv_pte = env.ptw_walk(0x2000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!inv_pte.ok || !inv_pte.fault || inv_pte.cause != EXC_LOAD_PAGE || inv_pte.tval != 0x2000ULL) {
      fail("V-048 Phase 3b: V=0 PTE must fault with EXC_LOAD_PAGE");
    }

    // 3c. Reserved W=1, R=0 PTE at VPN[0]=3
    env.write_phys_u64((l0_ppn << 12) + 3 * 8,
                       (0x203ULL << 10) | PTE_V | PTE_W | PTE_A | PTE_D);
    const WalkOutcome rsvd_pte = env.ptw_walk(0x3000ULL, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!rsvd_pte.ok || !rsvd_pte.fault || rsvd_pte.cause != EXC_STORE_PAGE || rsvd_pte.tval != 0x3000ULL) {
      fail("V-048 Phase 3c: reserved W=1,R=0 PTE must fault");
    }

    // 3d. Non-leaf pointer PTE at level 0 (R=W=X=0 at VPN[0]=4)
    env.write_phys_u64((l0_ppn << 12) + 4 * 8, (0x204ULL << 10) | PTE_V);
    const WalkOutcome l0_ptr = env.ptw_walk(0x4000ULL, XL_FETCH, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!l0_ptr.ok || !l0_ptr.fault || l0_ptr.cause != EXC_INSN_PAGE) {
      fail("V-048 Phase 3d: level-0 non-leaf PTE must fault");
    }

    // 3e. Misaligned 2 MiB superpage at VPN[2]=0, VPN[1]=3 (PPN[8:0] = 1 != 0)
    env.write_phys_u64((l1_ppn << 12) + 3 * 8,
                       (((0x400ULL << 9) | 1ULL) << 10) | PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
    const WalkOutcome mis_2m = env.ptw_walk(0x0000000000600000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!mis_2m.ok || !mis_2m.fault || mis_2m.cause != EXC_LOAD_PAGE) {
      fail("V-048 Phase 3e: misaligned 2 MiB superpage (PPN[8:0]!=0) must fault");
    }

    // 3f. Misaligned 1 GiB superpage at VPN[2]=2 (PPN[17:0] = 0x10 != 0)
    env.write_phys_u64((root_ppn << 12) + 2 * 8,
                       (((1ULL << 18) | 0x10ULL) << 10) | PTE_V | PTE_R | PTE_A);
    const WalkOutcome mis_1g = env.ptw_walk(0x0000000080000000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!mis_1g.ok || !mis_1g.fault || mis_1g.cause != EXC_LOAD_PAGE) {
      fail("V-048 Phase 3f: misaligned 1 GiB superpage (PPN[17:0]!=0) must fault");
    }
  }

  // ==========================================================================
  // Phase 4: R/W/X/U Permission Matrix + sstatus.SUM & sstatus.MXR
  // ==========================================================================
  if (fail_reason.empty()) {
    // VPN[0]=5: User page (U=1, R=1, W=1, X=1, A=1, D=1)
    env.write_phys_u64((l0_ppn << 12) + 5 * 8,
                       (0x205ULL << 10) | PTE_V | PTE_U | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D);
    // VPN[0]=6: Execute-only S-page (U=0, R=0, W=0, X=1, A=1)
    env.write_phys_u64((l0_ppn << 12) + 6 * 8,
                       (0x206ULL << 10) | PTE_V | PTE_X | PTE_A);

    // 4a. U-mode accessing S-page (VPN[0]=1, U=0) -> must fault
    const WalkOutcome u_on_s = env.ptw_walk(0x1000ULL, XL_LOAD, PRIV_U, SATP_MODE_SV39, root_ppn);
    if (!u_on_s.fault || u_on_s.cause != EXC_LOAD_PAGE) {
      fail("V-048 Phase 4a: U-mode load from U=0 page must fault");
    }

    // 4b. S-mode load from U=1 page (VPN[0]=5) with SUM=0 -> must fault
    const WalkOutcome s_u_sum0 = env.ptw_walk(
        0x5000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn, /*sum=*/false, /*mxr=*/false);
    // S-mode load from U=1 page with SUM=1 -> must succeed
    const WalkOutcome s_u_sum1 = env.ptw_walk(
        0x5000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn, /*sum=*/true, /*mxr=*/false);
    // S-mode instruction fetch from U=1 page with SUM=1 -> MUST still fault!
    const WalkOutcome s_u_exec = env.ptw_walk(
        0x5000ULL, XL_FETCH, PRIV_S, SATP_MODE_SV39, root_ppn, /*sum=*/true, /*mxr=*/false);
    if (!s_u_sum0.fault || s_u_sum0.cause != EXC_LOAD_PAGE ||
        s_u_sum1.fault || s_u_sum1.pa != 0x205000ULL ||
        !s_u_exec.fault || s_u_exec.cause != EXC_INSN_PAGE) {
      fail("V-048 Phase 4b: S-mode U-page SUM=0/SUM=1/fetch permission mismatch");
    }

    // 4c. S-mode load from X-only page (VPN[0]=6) with MXR=0 vs MXR=1
    const WalkOutcome mxr0 = env.ptw_walk(
        0x6000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn, /*sum=*/false, /*mxr=*/false);
    const WalkOutcome mxr1 = env.ptw_walk(
        0x6000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn, /*sum=*/false, /*mxr=*/true);
    if (!mxr0.fault || mxr0.cause != EXC_LOAD_PAGE ||
        mxr1.fault || mxr1.pa != 0x206000ULL) {
      fail("V-048 Phase 4c: MXR=0 vs MXR=1 on execute-only page failed");
    }
  }

  // ==========================================================================
  // Phase 5: Svade A=0 / D=0 Page Faults & Zero Hardware PTE Writes
  // ==========================================================================
  if (fail_reason.empty()) {
    const uint64_t pte_a0_addr = (l0_ppn << 12) + 7 * 8;
    const uint64_t pte_d0_addr = (l0_ppn << 12) + 8 * 8;
    const uint64_t pte_a0_val  = (0x207ULL << 10) | PTE_V | PTE_R | PTE_W | PTE_X;  // A=0, D=0
    const uint64_t pte_d0_val  = (0x208ULL << 10) | PTE_V | PTE_R | PTE_W | PTE_A;  // A=1, D=0
    env.write_phys_u64(pte_a0_addr, pte_a0_val);
    env.write_phys_u64(pte_d0_addr, pte_d0_val);

    const WalkOutcome w_a0 = env.ptw_walk(0x7000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    const WalkOutcome w_d0_ld = env.ptw_walk(0x8000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    const WalkOutcome w_d0_st = env.ptw_walk(0x8000ULL, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn);

    if (!w_a0.fault || w_a0.cause != EXC_LOAD_PAGE ||
        w_d0_ld.fault || w_d0_ld.pa != 0x208000ULL ||
        !w_d0_st.fault || w_d0_st.cause != EXC_STORE_PAGE ||
        env.pte_writes_ptw != 0 ||
        env.read_phys_u64(pte_a0_addr) != pte_a0_val ||
        env.read_phys_u64(pte_d0_addr) != pte_d0_val) {
      fail("V-048 Phase 5: Svade A=0/D=0 fault or hardware PTE write violation");
    }
  }

  // ==========================================================================
  // Phase 6: PTE Physical Access Fault vs Page Fault & Cross-Page / PMP Priority
  // ==========================================================================
  if (fail_reason.empty()) {
    // 6a. VPN[0]=9 points to PTE at (l0_ppn << 12) + 9*8, mark that PTE address as bus-faulting
    const uint64_t bad_pte_pa = (l0_ppn << 12) + 9 * 8;
    env.fault_paddrs.insert(bad_pte_pa);
    const WalkOutcome pte_bus_err = env.ptw_walk(
        0x9000ULL, XL_LOAD, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (!pte_bus_err.fault || pte_bus_err.cause != EXC_LOAD_ACCESS ||
        pte_bus_err.tval != 0x9000ULL) {
      fail("V-048 Phase 6a: PTE physical bus error must report EXC_LOAD_ACCESS (5), not page fault");
    }
    env.fault_paddrs.erase(bad_pte_pa);

    // 6b. Cross-page access at 0x1FFC..0x2003 (page 0x1000 mapped, page 0x2000 unmapped V=0)
    const WalkOutcome cp_lo = env.ptw_walk(0x1FFCULL, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn);
    const WalkOutcome cp_hi = env.ptw_walk(0x2000ULL, XL_STORE, PRIV_S, SATP_MODE_SV39, root_ppn);
    if (cp_lo.fault || !cp_hi.fault || cp_hi.cause != EXC_STORE_PAGE || cp_hi.tval != 0x2000ULL) {
      fail("V-048 Phase 6b: cross-page store second-page fault attribution failed");
    }

    // 6c. Translated page (0x1000 -> PA 0x200000) denied by PMP reports EXC_STORE_ACCESS (7)
    // with tval = VA (0x1040), whereas unmapped VA (0x2040) reports EXC_STORE_PAGE (15) first!
    const LsuOutcome pmp_on_translated = env.lsu_exec(
        99, true, 0x200040ULL, 0, SZ_DBL, false, 0x1234ULL,
        false, false, 0, false, false, false, false,
        /*pmp_deny=*/true, /*req_tval=*/0x1040ULL);
    if (!pmp_on_translated.fault || pmp_on_translated.cause != EXC_STORE_ACCESS ||
        pmp_on_translated.tval != 0x1040ULL) {
      fail("V-048 Phase 6c: PMP denial after Sv39 translation must report EXC_STORE_ACCESS with VA tval");
    }
  }

  // ==========================================================================
  // Phase 7: PTW Cancel Protocol (Valid/Ready Stability & Stale Beat Drain)
  // ==========================================================================
  if (fail_reason.empty()) {
    env.auto_serve_pte = false;
    env.dut->ptw_xl_rsp_ready_i = 1;
    env.dut->ptw_xl_cancel_i = 0;
    env.dut->ptw_mem_rsp_valid_i = 0;
    env.dut->ptw_mem_rsp_rdata_i = 0;
    env.dut->ptw_mem_rsp_fault_i = 0;

    // 7a. Cancel while !pte_req_ready_i: pte_req_valid_o must stay high until ready!
    env.dut->ptw_mem_req_ready_i = 0;
    env.dut->ptw_xl_va_i = 0x1000ULL;
    env.dut->ptw_xl_kind_i = XL_LOAD;
    env.dut->ptw_xl_priv_i = PRIV_S;
    env.dut->ptw_xl_mode_i = SATP_MODE_SV39;
    env.dut->ptw_xl_ppn_i = root_ppn;
    env.dut->ptw_xl_sum_i = 0;
    env.dut->ptw_xl_mxr_i = 0;
    env.dut->ptw_xl_valid_i = 1;
    env.eval();
    if (!env.dut->ptw_xl_ready_o) {
      fail("V-048 Phase 7a: PTW was not ready before cancel stability check");
    }
    env.tick();
    env.dut->ptw_xl_valid_i = 0;
    env.eval();

    if (!env.dut->ptw_mem_req_valid_o) {
      fail("V-048 Phase 7a: PTW did not assert pte_req_valid_o in ST_READ");
    }
    const uint64_t stalled_addr = env.dut->ptw_mem_req_addr_o;
    const uint32_t cancel_ctr_before = env.dut->o_ptw_cancel_ctr_o;

    // Pulse cancel while pte_req_ready_i == 0
    env.dut->ptw_xl_cancel_i = 1;
    env.tick();
    env.dut->ptw_xl_cancel_i = 0;
    env.eval();

    if (!env.dut->ptw_mem_req_valid_o || env.dut->ptw_mem_req_addr_o != stalled_addr) {
      fail("V-048 Phase 7a: pte_req_valid_o or addr dropped under !pte_req_ready_i after cancel");
    }
    if (env.dut->ptw_xl_rsp_valid_o || env.dut->ptw_xl_ready_o) {
      fail("V-048 Phase 7a: PTW exited ST_READ or fired response before beat drained");
    }

    for (int i = 0; i < 2; ++i) {
      env.tick();
      if (!env.dut->ptw_mem_req_valid_o || env.dut->ptw_mem_req_addr_o != stalled_addr ||
          env.dut->ptw_xl_rsp_valid_o) {
        fail("V-048 Phase 7a: valid/ready stability violated during stalled cancel drain");
      }
    }

    // Now accept the offered PTE request; pte_req_valid_o drops only after ready.
    env.dut->ptw_mem_req_ready_i = 1;
    env.tick();
    env.dut->ptw_mem_req_ready_i = 0;
    env.eval();
    if (env.dut->ptw_mem_req_valid_o || env.dut->ptw_xl_ready_o || env.dut->ptw_xl_rsp_valid_o) {
      fail("V-048 Phase 7a: PTW did not wait for in-flight response after beat acceptance");
    }

    // Deliver the response for the cancelled beat -> must be discarded cleanly.
    env.dut->ptw_mem_rsp_valid_i = 1;
    env.dut->ptw_mem_rsp_rdata_i = env.read_phys_u64(stalled_addr);
    env.dut->ptw_mem_rsp_fault_i = 0;
    env.tick();
    env.dut->ptw_mem_rsp_valid_i = 0;
    env.eval();

    if (env.dut->ptw_xl_rsp_valid_o || !env.dut->ptw_xl_ready_o ||
        env.dut->o_ptw_cancel_ctr_o != cancel_ctr_before + 1U) {
      fail("V-048 Phase 7a: PTW failed to discard cancelled beat and return cleanly to IDLE");
    }
  }

  if (fail_reason.empty()) {
    // 7b. Cancel while beat is in-flight, followed immediately by a new walk with delayed stale beat.
    env.auto_serve_pte = false;
    env.dut->ptw_mem_req_ready_i = 1;
    env.dut->ptw_mem_rsp_valid_i = 0;
    env.dut->ptw_mem_rsp_fault_i = 0;
    env.dut->ptw_xl_cancel_i = 0;

    // Start Walk 1 (0x40000000ULL) and let its L2 PTE beat be accepted by memory.
    env.dut->ptw_xl_va_i = 0x40000000ULL;
    env.dut->ptw_xl_kind_i = XL_FETCH;
    env.dut->ptw_xl_priv_i = PRIV_S;
    env.dut->ptw_xl_mode_i = SATP_MODE_SV39;
    env.dut->ptw_xl_ppn_i = root_ppn;
    env.dut->ptw_xl_valid_i = 1;
    env.eval();
    env.tick();
    env.dut->ptw_xl_valid_i = 0;
    env.eval();
    if (!env.dut->ptw_mem_req_valid_o) {
      fail("V-048 Phase 7b: Walk 1 did not issue PTE request");
    }
    env.tick();  // Memory accepts Walk 1's PTE read; beat_sent_q becomes 1.
    if (env.dut->ptw_mem_req_valid_o) {
      fail("V-048 Phase 7b: Walk 1 kept pte_req_valid_o high after ready");
    }

    // Cancel Walk 1 while its memory response is still in flight.
    env.dut->ptw_xl_cancel_i = 1;
    env.tick();
    env.dut->ptw_xl_cancel_i = 0;
    env.eval();

    // Immediately present Walk 2 (0x1000ABC -> PA 0x200ABC) while stale beat is undelivered.
    env.dut->ptw_xl_va_i = 0x0000000000001ABCULL;
    env.dut->ptw_xl_kind_i = XL_LOAD;
    env.dut->ptw_xl_priv_i = PRIV_S;
    env.dut->ptw_xl_mode_i = SATP_MODE_SV39;
    env.dut->ptw_xl_ppn_i = root_ppn;
    env.dut->ptw_xl_valid_i = 1;
    env.eval();

    if (env.dut->ptw_xl_ready_o) {
      fail("V-048 Phase 7b: PTW accepted Walk 2 before draining cancelled Walk 1 beat");
    }
    for (int i = 0; i < 2; ++i) {
      env.tick();
      if (env.dut->ptw_xl_ready_o || env.dut->ptw_mem_req_valid_o || env.dut->ptw_xl_rsp_valid_o) {
        fail("V-048 Phase 7b: PTW leaked ready/mem_req/rsp while cancelled beat remained in flight");
      }
    }

    // Deliver a poisoned stale leaf PTE for Walk 1 (PPN = 0xDEAD).
    env.dut->ptw_mem_rsp_valid_i = 1;
    env.dut->ptw_mem_rsp_rdata_i = (0xDEADULL << 10) | PTE_V | PTE_R | PTE_A;
    env.dut->ptw_mem_rsp_fault_i = 0;
    env.tick();
    env.dut->ptw_mem_rsp_valid_i = 0;
    env.eval();

    if (env.dut->ptw_xl_rsp_valid_o || !env.dut->ptw_xl_ready_o) {
      fail("V-048 Phase 7b: stale beat either generated a response or failed to return to IDLE");
    }

    // Now let Walk 2 be accepted and run cleanly under auto_serve_pte.
    env.auto_serve_pte = true;
    WalkOutcome w2;
    for (int step = 0; step < 32; ++step) {
      const bool req_accepted = env.dut->ptw_xl_valid_i && env.dut->ptw_xl_ready_o;
      if (env.dut->ptw_xl_rsp_valid_o) {
        w2.ok = true;
        w2.fault = env.dut->ptw_xl_fault_o != 0;
        w2.cause = env.dut->ptw_xl_cause_o;
        w2.pa = env.dut->ptw_xl_pa_o;
        env.dut->ptw_xl_valid_i = 0;
        env.tick();
        break;
      }
      env.tick();
      if (req_accepted) {
        env.dut->ptw_xl_valid_i = 0;
        env.eval();
      }
    }
    env.dut->ptw_xl_valid_i = 0;
    env.eval();
    if (!w2.ok || w2.fault || w2.pa != 0x200ABCULL) {
      fail("V-048 Phase 7b: subsequent Walk 2 was corrupted by delayed stale beat");
    }
  }

  mosaic::ResultRecord rec;
  rec.case_name = "sv39.v048_acceptance";
  rec.task = "V-048";
  rec.passed = fail_reason.empty();
  rec.cycles = env.cycle;
  rec.seed = opt.seed;
  rec.failure_reason = fail_reason;
  rec.metrics["ptw_walks_completed"] = std::to_string(env.dut->o_ptw_walk_ctr_o);
  rec.metrics["ptw_faults_verified"] = std::to_string(env.dut->o_ptw_fault_ctr_o);
  rec.metrics["ptw_ad_faults_verified"] = std::to_string(env.dut->o_ptw_ad_fault_ctr_o);
  mosaic::write_result_json(opt.out_dir, rec);

  if (!rec.passed) {
    std::cerr << "FAIL [sv39.v048_acceptance]: " << fail_reason << "\n";
    return 1;
  }
  return 0;
}
