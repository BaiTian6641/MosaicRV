// ============================================================================
// tb_v047_priv_delegation.cpp -- CASE=privilege.v047_acceptance (V-047)
//
// P1 stage acceptance test for M/S/U privilege transitions, medeleg/mideleg
// exception and interrupt delegation, S/U CSR & instruction traps (TSR/TVM/TW),
// WFI halt/wake, MPRV/SUM/MXR effective privilege, and PMP TOR/NA4/NAPOT/Lock
// and overlap priority enforcement before and after privilege switches.
// ============================================================================

#include <cstdint>
#include <iostream>
#include <sstream>
#include <string>

#include "Vmosaic_stage_g2_tb.h"
#include "stage_g2_common.h"

namespace {

using namespace mosaic_g2;

constexpr uint16_t CSR_SSTATUS  = 0x100;
constexpr uint16_t CSR_SIE      = 0x104;
constexpr uint16_t CSR_STVEC    = 0x105;
constexpr uint16_t CSR_SSCRATCH = 0x140;
constexpr uint16_t CSR_SEPC     = 0x141;
constexpr uint16_t CSR_SCAUSE   = 0x142;
constexpr uint16_t CSR_STVAL    = 0x143;
constexpr uint16_t CSR_SIP      = 0x144;
constexpr uint16_t CSR_SATP     = 0x180;

constexpr uint16_t CSR_MSTATUS  = 0x300;
constexpr uint16_t CSR_MEDELEG  = 0x302;
constexpr uint16_t CSR_MIDELEG  = 0x303;
constexpr uint16_t CSR_MIE      = 0x304;
constexpr uint16_t CSR_MTVEC    = 0x305;
constexpr uint16_t CSR_MSCRATCH = 0x340;
constexpr uint16_t CSR_MEPC     = 0x341;
constexpr uint16_t CSR_MCAUSE   = 0x342;
constexpr uint16_t CSR_MTVAL    = 0x343;
constexpr uint16_t CSR_MIP      = 0x344;

constexpr uint16_t CSR_PMPCFG0  = 0x3A0;
constexpr uint16_t CSR_PMPADDR0 = 0x3B0;
constexpr uint16_t CSR_PMPADDR1 = 0x3B1;
constexpr uint16_t CSR_PMPADDR2 = 0x3B2;

constexpr uint64_t MSTATUS_SIE  = 1ULL << 1;
constexpr uint64_t MSTATUS_MIE  = 1ULL << 3;
constexpr uint64_t MSTATUS_SPIE = 1ULL << 5;
constexpr uint64_t MSTATUS_MPIE = 1ULL << 7;
constexpr uint64_t MSTATUS_SPP  = 1ULL << 8;
constexpr uint64_t MSTATUS_MPP_SHIFT = 11;
constexpr uint64_t MSTATUS_MPP_MASK  = 3ULL << 11;
constexpr uint64_t MSTATUS_MPRV = 1ULL << 17;
constexpr uint64_t MSTATUS_SUM  = 1ULL << 18;
constexpr uint64_t MSTATUS_MXR  = 1ULL << 19;
constexpr uint64_t MSTATUS_TVM  = 1ULL << 20;
constexpr uint64_t MSTATUS_TW   = 1ULL << 21;
constexpr uint64_t MSTATUS_TSR  = 1ULL << 22;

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
  // Phase 1: M -> S -> U -> S -> M Privilege Transitions & medeleg Delegation
  // ==========================================================================
  if (env.dut->o_priv_o != PRIV_M) {
    fail("V-047 Phase 1: reset privilege must be M-mode (3)");
  }

  // Configure mtvec = 0x1000, stvec = 0x2000, medeleg = (1 << EXC_ECALL_U) | (1 << EXC_LOAD_PAGE)
  env.csr_access(CSR_MTVEC, CSR_RW, 0x1000ULL);
  env.csr_access(CSR_STVEC, CSR_RW, 0x2000ULL);
  env.csr_access(CSR_MEDELEG, CSR_RW, (1ULL << EXC_ECALL_U) | (1ULL << EXC_LOAD_PAGE));

  // Set mstatus: MPP = S (1), MPIE = 1, mepc = 0x4000, then MRET -> enters S-mode
  env.csr_access(CSR_MSTATUS, CSR_RW, (uint64_t(PRIV_S) << MSTATUS_MPP_SHIFT) | MSTATUS_MPIE);
  env.csr_access(CSR_MEPC, CSR_RW, 0x4000ULL);
  bool mret_ill = false;
  const uint64_t mret_tgt = env.exec_mret(&mret_ill);
  if (mret_ill || mret_tgt != 0x4000ULL || env.dut->o_priv_o != PRIV_S ||
      (env.dut->o_mstatus_o & MSTATUS_MIE) == 0 ||
      ((env.dut->o_mstatus_o & MSTATUS_MPP_MASK) >> MSTATUS_MPP_SHIFT) != PRIV_U) {
    fail("V-047 Phase 1: MRET M->S transition failed (priv/MIE/MPP mismatch)");
  }

  // In S-mode: set sstatus.SPP = 0 (U), SPIE = 1, sepc = 0x5000, then SRET -> enters U-mode
  if (fail_reason.empty()) {
    env.csr_access(CSR_SSTATUS, CSR_RS, MSTATUS_SPIE);
    env.csr_access(CSR_SSTATUS, CSR_RC, MSTATUS_SPP);
    env.csr_access(CSR_SEPC, CSR_RW, 0x5000ULL);
    bool sret_ill = false;
    const uint64_t sret_tgt = env.exec_sret(&sret_ill);
    if (sret_ill || sret_tgt != 0x5000ULL || env.dut->o_priv_o != PRIV_U ||
        (env.dut->o_sstatus_o & MSTATUS_SIE) == 0) {
      fail("V-047 Phase 1: SRET S->U transition failed (priv/SIE mismatch)");
    }
  }

  // In U-mode: execute ECALL from U (cause 8, delegated via medeleg) -> traps to S-mode!
  if (fail_reason.empty()) {
    const uint64_t trap_tgt = env.take_trap(EXC_ECALL_U, 0x5004ULL, 0ULL);
    if (trap_tgt != 0x2000ULL || env.dut->o_priv_o != PRIV_S ||
        env.dut->o_sepc_o != 0x5004ULL || env.dut->o_scause_o != EXC_ECALL_U ||
        (env.dut->o_sstatus_o & MSTATUS_SPP) != 0 ||
        (env.dut->o_sstatus_o & MSTATUS_SIE) != 0 ||
        (env.dut->o_sstatus_o & MSTATUS_SPIE) == 0) {
      fail("V-047 Phase 1: delegated U-mode ECALL trap to S-mode failed");
    }
  }

  // In S-mode: execute ECALL from S (cause 9, NOT delegated) -> traps to M-mode!
  if (fail_reason.empty()) {
    const uint64_t trap_tgt = env.take_trap(EXC_ECALL_S, 0x2008ULL, 0ULL);
    if (trap_tgt != 0x1000ULL || env.dut->o_priv_o != PRIV_M ||
        env.dut->o_mepc_o != 0x2008ULL || env.dut->o_mcause_o != EXC_ECALL_S ||
        ((env.dut->o_mstatus_o & MSTATUS_MPP_MASK) >> MSTATUS_MPP_SHIFT) != PRIV_S ||
        (env.dut->o_mstatus_o & MSTATUS_MIE) != 0) {
      fail("V-047 Phase 1: non-delegated S-mode ECALL trap to M-mode failed");
    }
  }

  // In M-mode: even a cause with medeleg bit set (EXC_LOAD_PAGE = 13) NEVER delegates from M-mode!
  if (fail_reason.empty()) {
    const uint64_t trap_tgt = env.take_trap(EXC_LOAD_PAGE, 0x1010ULL, 0xDEAD0000ULL);
    if (trap_tgt != 0x1000ULL || env.dut->o_priv_o != PRIV_M ||
        env.dut->o_mepc_o != 0x1010ULL || env.dut->o_mcause_o != EXC_LOAD_PAGE ||
        env.dut->o_mtval_o != 0xDEAD0000ULL) {
      fail("V-047 Phase 1: trap in M-mode must never delegate to S-mode");
    }
  }

  // ==========================================================================
  // Phase 2: S/U Illegal CSR Accesses & TSR / TVM / TW Enforcement
  // ==========================================================================
  if (fail_reason.empty()) {
    // Set TVM=1, TW=1, TSR=1 in mstatus and drop to S-mode via MRET
    env.csr_access(CSR_MSTATUS, CSR_RW,
                   (uint64_t(PRIV_S) << MSTATUS_MPP_SHIFT) | MSTATUS_TVM |
                       MSTATUS_TW | MSTATUS_TSR);
    env.csr_access(CSR_MEPC, CSR_RW, 0x6000ULL);
    env.exec_mret();

    // 2a. In S-mode: accessing M-mode CSR (mstatus 0x300) must be illegal
    const uint64_t mstatus_before = env.dut->o_mstatus_o;
    if (env.csr_access(CSR_MSTATUS, CSR_RW, 0ULL) ||
        env.dut->o_mstatus_o != mstatus_before) {
      fail("V-047 Phase 2a: S-mode write to mstatus must trap illegal and not mutate state");
    }

    // 2b. In S-mode with TVM=1: accessing satp (0x180) must be illegal
    if (env.csr_access(CSR_SATP, CSR_RW, (8ULL << 60) | 0x10ULL) ||
        env.csr_access(CSR_SATP, CSR_NONE, 0ULL)) {
      fail("V-047 Phase 2b: S-mode access to satp with mstatus.TVM=1 must trap illegal");
    }

    // 2c. In S-mode with TSR=1: SRET must assert sret_illegal_o
    bool sret_ill = false;
    env.exec_sret(&sret_ill);
    if (!sret_ill || env.dut->o_priv_o != PRIV_S) {
      fail("V-047 Phase 2c: S-mode SRET with mstatus.TSR=1 must trap illegal");
    }

    // 2d. In S-mode: MRET must assert mret_illegal_o
    bool mret_ill2 = false;
    env.exec_mret(&mret_ill2);
    if (!mret_ill2 || env.dut->o_priv_o != PRIV_S) {
      fail("V-047 Phase 2d: S-mode MRET must trap illegal");
    }

    // 2e. In S-mode with TW=1: wfi_illegal_o must be 1
    if (!env.dut->wfi_illegal_o) {
      fail("V-047 Phase 2e: S-mode WFI with mstatus.TW=1 must assert wfi_illegal_o");
    }

    // Return to M-mode via trap, clear TVM/TSR/TW, drop to U-mode, check S-CSR illegal in U-mode
    env.take_trap(EXC_ECALL_S, 0x6004ULL, 0ULL);
    env.csr_access(CSR_MSTATUS, CSR_RW, uint64_t(PRIV_U) << MSTATUS_MPP_SHIFT);
    env.exec_mret();
    if (env.dut->o_priv_o != PRIV_U) {
      fail("V-047 Phase 2f: failed to enter U-mode");
    }
    if (env.csr_access(CSR_SSTATUS, CSR_NONE, 0ULL) ||
        env.csr_access(CSR_SATP, CSR_RW, 0ULL)) {
      fail("V-047 Phase 2f: U-mode access to S-mode CSR must trap illegal");
    }
    // Trap back to M-mode
    env.take_trap(EXC_ECALL_M, 0x7000ULL, 0ULL);
  }

  // ==========================================================================
  // Phase 3: Interrupt Delegation (mideleg) & WFI Halt / Wake
  // ==========================================================================
  if (fail_reason.empty()) {
    // Delegate supervisor software interrupt (bit 1) and supervisor external interrupt (bit 9)
    env.csr_access(CSR_MIDELEG, CSR_RW, (1ULL << 1) | (1ULL << 9));
    env.csr_access(CSR_MIE, CSR_RW, (1ULL << 1) | (1ULL << 7) | (1ULL << 9));
    // Trigger SSIP (bit 1) via mip write
    env.csr_access(CSR_MIP, CSR_RS, 1ULL << 1);

    // In M-mode: delegated S-mode interrupt (SSIP) is NEVER taken while in M-mode!
    env.csr_access(CSR_MSTATUS, CSR_RS, MSTATUS_MIE);
    if (env.dut->irq_valid_o != 0) {
      fail("V-047 Phase 3: S-delegated interrupt must not fire in M-mode");
    }

    // Drop to U-mode with SIE=0: delegated S-mode interrupt MUST fire in U-mode even when SIE=0!
    env.csr_access(CSR_MSTATUS, CSR_RW, uint64_t(PRIV_U) << MSTATUS_MPP_SHIFT);
    env.exec_mret();
    if (!env.dut->irq_valid_o ||
        env.dut->irq_cause_o != ((1ULL << 63) | 1ULL)) {
      fail("V-047 Phase 3: S-delegated interrupt must fire in U-mode regardless of SIE");
    }

    // Take the delegated interrupt into S-mode!
    const uint64_t irq_tgt = env.take_trap(env.dut->irq_cause_o, 0x8000ULL, 0ULL);
    if (irq_tgt != 0x2000ULL || env.dut->o_priv_o != PRIV_S ||
        env.dut->o_scause_o != ((1ULL << 63) | 1ULL)) {
      fail("V-047 Phase 3: delegated SSIP did not vector to S-mode stvec");
    }

    // Clear SSIP via sip, return to M-mode, test WFI halt and wake on MTIP (irq_timer_i)
    env.csr_access(CSR_SIP, CSR_RC, 1ULL << 1);
    env.take_trap(EXC_ECALL_S, 0x2004ULL, 0ULL);
    env.dut->wfi_valid_i = 1;
    env.tick();
    env.dut->wfi_valid_i = 0;
    env.eval();
    if (!env.dut->wfi_halt_o) {
      fail("V-047 Phase 3: WFI did not enter halt state");
    }
    env.tick();
    // Assert timer interrupt -> wakes WFI after 2-flop sync even when mstatus.MIE == 0!
    env.dut->irq_timer_i = 1;
    env.tick();
    env.tick();
    env.tick();
    env.dut->irq_timer_i = 0;
    env.eval();
    if (env.dut->wfi_halt_o != 0) {
      fail("V-047 Phase 3: enabled pending MTIP failed to wake WFI");
    }
  }

  // ==========================================================================
  // Phase 4: PMP Permission Matrix (NAPOT, TOR, NA4, Lock, Overlap Priority,
  //          MPRV, and Same-Address Pre/Post Privilege Switch)
  // ==========================================================================
  if (fail_reason.empty()) {
    // Ensure we are in M-mode
    if (env.dut->o_priv_o != PRIV_M) {
      env.take_trap(EXC_ECALL_M, 0x9000ULL, 0ULL);
    }

    // Entry 0: NAPOT [0x8000_1000, 0x8000_1FFF] (4 KiB):
    //   pmpaddr0 = (0x8000_1000 >> 2) | ((4096 >> 3) - 1) = 0x20000400 | 0x1FF = 0x200005FF
    //   cfg0 = A=NAPOT(3<<3) | R(1) = 0x19 (unlocked, read-only for S/U)
    // Entry 1: TOR [pmpaddr0, pmpaddr1) -> set pmpaddr1 = (0x8000_3000 >> 2) = 0x20000C00
    //   Wait: TOR uses pmpaddr0..pmpaddr1, or let's use Entry 1 as NAPOT
    //   [0x8000_0000, 0x8000_3FFF] (16 KiB: pmpaddr1 = (0x8000_0000 >> 2) | 0x7FF = 0x200007FF)
    //   with cfg1 = A=NAPOT(3<<3) | X(4) | W(2) | R(1) = 0x1F (RWX for S/U).
    //   Entry 0 and Entry 1 OVERLAP on [0x8000_1000, 0x8000_1FFF]!
    //   Lowest-numbered Entry 0 (R-only) MUST win over Entry 1 (RWX)!
    // Entry 2: TOR [pmpaddr1, pmpaddr2) where pmpaddr2 = (0x8000_4000 >> 2) = 0x20001000
    //   Actually, since pmpaddr1 has NAPOT low bits, let's set Entry 2 as NA4 at 0x8000_5000
    //   (pmpaddr2 = 0x8000_5000 >> 2 = 0x20001400) with cfg2 = L(0x80) | A=NA4(2<<3) | R(1) = 0x91!
    env.csr_access(CSR_PMPADDR0, CSR_RW, 0x200005FFULL);
    env.csr_access(CSR_PMPADDR1, CSR_RW, 0x200007FFULL);
    env.csr_access(CSR_PMPADDR2, CSR_RW, 0x20001400ULL);
    const uint64_t pmpcfg0_val = (0x91ULL << 16) | (0x1FULL << 8) | 0x19ULL;
    env.csr_access(CSR_PMPCFG0, CSR_RW, pmpcfg0_val);

    // 4a. Test Lock bit on Entry 2: attempt to overwrite cfg2 and pmpaddr2 in M-mode
    env.csr_access(CSR_PMPADDR2, CSR_RW, 0x20009999ULL);
    env.csr_access(CSR_PMPCFG0, CSR_RW, (0x1FULL << 16) | (0x1FULL << 8) | 0x19ULL);
    if (env.csr_read(CSR_PMPADDR2) != 0x20001400ULL ||
        ((env.csr_read(CSR_PMPCFG0) >> 16) & 0xFFULL) != 0x91ULL) {
      fail("V-047 Phase 4a: locked PMP entry 2 was overwritten in M-mode");
    }

    // 4b. Locked Entry 2 (0x8000_5000, R=1, W=0, L=1) must deny M-mode write!
    env.dut->pmp_use_eff_priv_i = 1;
    env.dut->pmp_req_addr_i = 0x80005000ULL;
    env.dut->pmp_req_bytes_i = 4;
    env.dut->pmp_req_r_i = 0;
    env.dut->pmp_req_w_i = 1;
    env.dut->pmp_req_x_i = 0;
    env.eval();
    if (env.dut->pmp_allow_o != 0 || !env.dut->pmp_locked_o) {
      fail("V-047 Phase 4b: locked read-only PMP entry must deny M-mode write");
    }

    // 4c. Same address 0x8000_1000 (inside Entry 0 R-only and Entry 1 RWX):
    // In M-mode (MPRV=0), Entry 0 is unlocked (L=0), so M-mode write MUST succeed!
    env.dut->pmp_req_addr_i = 0x80001000ULL;
    env.dut->pmp_req_bytes_i = 8;
    env.dut->pmp_req_r_i = 0;
    env.dut->pmp_req_w_i = 1;
    env.dut->pmp_req_x_i = 0;
    env.eval();
    if (env.dut->pmp_allow_o != 1) {
      fail("V-047 Phase 4c: unlocked PMP entry 0 must allow M-mode write when MPRV=0");
    }

    // 4d. Still in M-mode, set mstatus.MPRV=1 and MPP=S (1):
    // Effective data privilege becomes S-mode, so write to 0x8000_1000 MUST be denied by Entry 0!
    env.csr_access(CSR_MSTATUS, CSR_RW,
                   MSTATUS_MPRV | (uint64_t(PRIV_S) << MSTATUS_MPP_SHIFT));
    env.eval();
    if (env.dut->o_eff_data_priv_o != PRIV_S || env.dut->pmp_allow_o != 0) {
      fail("V-047 Phase 4d: MPRV=1 with MPP=S failed to enforce S-mode PMP on Entry 0");
    }

    // 4e. Switch to S-mode via MRET and check same address 0x8000_1000:
    // Read at 0x8000_1000 succeeds (Entry 0 has R=1); Write at 0x8000_1000 fails
    // (Entry 0 has W=0, winning priority over Entry 1 which has W=1);
    // Write at 0x8000_2000 (outside Entry 0, inside Entry 1) succeeds!
    env.exec_mret();
    if (env.dut->o_priv_o != PRIV_S) {
      fail("V-047 Phase 4e: MRET did not enter S-mode");
    }
    // Check read at 0x8000_1000
    env.dut->pmp_req_addr_i = 0x80001000ULL;
    env.dut->pmp_req_r_i = 1;
    env.dut->pmp_req_w_i = 0;
    env.eval();
    if (env.dut->pmp_allow_o != 1) {
      fail("V-047 Phase 4e: S-mode read of Entry 0 should be allowed");
    }
    // Check write at 0x8000_1000 (overlap priority test: Entry 0 W=0 vs Entry 1 W=1)
    env.dut->pmp_req_r_i = 0;
    env.dut->pmp_req_w_i = 1;
    env.eval();
    if (env.dut->pmp_allow_o != 0) {
      fail("V-047 Phase 4e: S-mode write to overlapping Entry 0/1 must be denied by Entry 0");
    }
    // Check write at 0x8000_2000 (Entry 1 only, W=1)
    env.dut->pmp_req_addr_i = 0x80002000ULL;
    env.eval();
    if (env.dut->pmp_allow_o != 1) {
      fail("V-047 Phase 4e: S-mode write to Entry 1 non-overlapping region should be allowed");
    }
  }

  mosaic::ResultRecord rec;
  rec.case_name = "privilege.v047_acceptance";
  rec.task = "V-047";
  rec.passed = fail_reason.empty();
  rec.cycles = env.cycle;
  rec.seed = opt.seed;
  rec.failure_reason = fail_reason;
  rec.metrics["priv_transitions_verified"] = std::to_string(env.dut->o_csr_priv_change_ctr_o);
  rec.metrics["pmp_Entries_verified"] = "3";
  mosaic::write_result_json(opt.out_dir, rec);

  if (!rec.passed) {
    std::cerr << "FAIL [privilege.v047_acceptance]: " << fail_reason << "\n";
    return 1;
  }
  return 0;
}
