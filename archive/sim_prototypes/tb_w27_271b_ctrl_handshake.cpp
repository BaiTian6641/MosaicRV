// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w27_271b_ctrl_handshake.cpp -- Wave 27 Track 27.1B [P1-W4-CTRL-01]
// Standalone W4 Chimera-MPU (`w4_chimera_mpu_top`) cfg/xcmd Handshake & Fault
// Verification Testbench.
//
// Verifies on real `w4_chimera_mpu_top`:
//   1. Global cycle-by-cycle contract monitor:
//        accept_xcmd(t) <=> (xcmd_ok_o(t+1) ^ xcmd_reject_o(t+1))
//        !(ok && reject), ok => fault==0, reject => fault!=0,
//        !accept_cfg(t) => !cfg_reject_o(t+1)
//   2. Busy quiet-switch (`PACK_QUIESCING`) backpressure (`ready_o == 0`).
//   3. 1-cycle valid pulse while busy -> zero spurious ok/reject.
//   4. Sustained valid across `PACK_QUIESCING` -> waits & completes uniquely.
//   5. Duplicate submit (`XCMD_VALIDATE`, `XCMD_ACTIVATE`) -> deterministic
//      `FAULT_CTRL_BAD_STATE (16)` without mutating active pack.
//   6. Switch interrupt (`XCMD_SWITCH_BANK` 0-reload dual-bank flip + busy
//      cfg/xcmd attempts during switch quiesce).
//   7. Bad-pack rejections (`FAULT_CTRL_BAD_HASH=13`, `CAPS_MISMATCH=14`,
//      `BUDGET_EXCEEDED=15`) preserving active pack + clean retry.
//   8. When compiled with `-DVM_FETCH_DISABLED`: verifies all handshake/fault/
//      status outputs tie cleanly to 0 when `ENABLE_CHIMERA_VM_FETCH==0`.
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "verilated.h"
#include "os_packs_data.h"

namespace {

constexpr uint8_t kPackEmpty     = 0;
constexpr uint8_t kPackStaged    = 1;
constexpr uint8_t kPackValidated = 2;
constexpr uint8_t kPackActive    = 3;
constexpr uint8_t kPackQuiescing = 4;

constexpr uint8_t kXcmdQuery      = 0;
constexpr uint8_t kXcmdStage      = 1;
constexpr uint8_t kXcmdValidate   = 2;
constexpr uint8_t kXcmdActivate   = 3;
constexpr uint8_t kXcmdEnter      = 4;
constexpr uint8_t kXcmdLeave      = 5;
constexpr uint8_t kXcmdInvalidate = 6;
constexpr uint8_t kXcmdStageCtl   = 7;

constexpr uint8_t kFaultBadHash   = 13;
constexpr uint8_t kFaultCaps      = 14;
constexpr uint8_t kFaultBudget    = 15;
constexpr uint8_t kFaultBadState  = 16;

struct PackDesc {
  const char* name;
  uint32_t hash;
  uint64_t sw0, sw1, sw2, sw3;
  uint64_t lut_ctrl;
  const std::vector<os_packs_data::LutEntry>& luts;
  const std::vector<uint64_t>& pvm;
  const std::vector<os_packs_data::TplEntry>& tpls;
};

struct XcmdOutcome {
  bool ok = false;
  bool reject = false;
  uint8_t fault = 0;
  int wait_cycles = 0;
};

class W4CtrlHarness {
 public:
  Vw4_chimera_mpu_top dut;
  uint64_t cycle = 0;
  uint64_t total_xcmd_accepted = 0;
  uint64_t total_cfg_accepted  = 0;
  uint64_t total_busy_wait_cyc = 0;
  uint64_t contract_violations = 0;

  void InitInputs() {
    dut.clk_i               = 0;
    dut.rst_ni              = 0;
    dut.cache_en_i          = 1;
    dut.fab_dyn_i           = 1;
    dut.fab_sched_mode_i    = 0;
    dut.fe_bpu_en_i         = 1;
    dut.fe_fast_fetch_en_i  = 1;
    dut.ztso_force_en_i     = 0;
    dut.imem_req_ready_i    = 0;
    dut.imem_rsp_valid_i    = 0;
    dut.imem_rsp_rdata_i    = 0;
    dut.imem_rsp_fault_i    = 0;
    dut.imem_rsp_id_i       = 0;
    dut.imem_rsp_epoch_i    = 0;
    dut.imem_rsp_len_i      = 4;
    dut.dmem_req_ready_i    = 0;
    dut.dmem_rsp_valid_i    = 0;
    dut.dmem_rsp_rdata_i    = 0;
    dut.dmem_rsp_fault_i    = 0;
    dut.snoop_inv_valid_i   = 0;
    dut.snoop_inv_all_i     = 0;
    dut.snoop_inv_pa_i      = 0;
    dut.irq_msip_i          = 0;
    dut.irq_mtip_i          = 0;
    dut.irq_meip_i          = 0;
    dut.irq_seip_i          = 0;
    dut.mtime_i             = 0;
    dut.pg16k_en_i          = 1;
    dut.chimera_inj_en_i    = 0;
    dut.chimera_inj_valid_i = 0;
    dut.chimera_inj_count_i = 0;
    dut.entropy_seed_i      = 0x1234u;
    dut.chimera_cfg_valid_i   = 0;
    dut.chimera_cfg_op_i      = 0;
    dut.chimera_cfg_idx_i     = 0;
    dut.chimera_cfg_subword_i = 0;
    dut.chimera_cfg_data_i    = 0;
    dut.chimera_xcmd_valid_i  = 0;
    dut.chimera_xcmd_op_i     = 0;
    dut.chimera_xcmd_arg_i    = 0;
    dut.coh_cmo_ready_i       = 1;
  }

  void Reset() {
    InitInputs();
    cycle = 0;
    dut.rst_ni = 0;
    for (int i = 0; i < 6; ++i) RawTickNoCheck();
    dut.rst_ni = 1;
    for (int i = 0; i < 6; ++i) RawTickNoCheck();
  }

  void RawTickNoCheck() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cycle;
  }

  // Advances 1 clock cycle and strictly checks the 1-cycle handshake contract.
  void TickChecked(bool* xcmd_accepted_out = nullptr,
                   bool* cfg_accepted_out  = nullptr) {
    dut.clk_i = 0;
    dut.eval();
    const bool cfg_acc  = (dut.chimera_cfg_valid_i  != 0) && (dut.chimera_cfg_ready_o  != 0);
    const bool xcmd_acc = (dut.chimera_xcmd_valid_i != 0) && (dut.chimera_xcmd_ready_o != 0);
    if (dut.chimera_xcmd_valid_i && !dut.chimera_xcmd_ready_o) ++total_busy_wait_cyc;
    if (dut.chimera_cfg_valid_i  && !dut.chimera_cfg_ready_o)  ++total_busy_wait_cyc;
    if (cfg_acc)  ++total_cfg_accepted;
    if (xcmd_acc) ++total_xcmd_accepted;

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cycle;

    const bool ok  = (dut.chimera_xcmd_ok_o != 0);
    const bool rej = (dut.chimera_xcmd_reject_o != 0);
    const uint8_t fault = static_cast<uint8_t>(dut.chimera_xcmd_fault_code_o);
    const bool cfg_rej = (dut.chimera_cfg_reject_o != 0);

    if (ok && rej) {
      std::cerr << "[FAIL cyc=" << cycle << "] ok && reject both asserted!\n";
      ++contract_violations;
    }
    if (ok && fault != 0) {
      std::cerr << "[FAIL cyc=" << cycle << "] ok=1 with nonzero fault=" << int(fault) << "\n";
      ++contract_violations;
    }
    if (rej && fault == 0) {
      std::cerr << "[FAIL cyc=" << cycle << "] reject=1 with zero fault!\n";
      ++contract_violations;
    }
    if (xcmd_acc && !(ok ^ rej)) {
      std::cerr << "[FAIL cyc=" << cycle << "] accepted xcmd had no unique outcome (ok="
                << ok << " rej=" << rej << ")\n";
      ++contract_violations;
    }
    if (!xcmd_acc && (ok || rej)) {
      std::cerr << "[FAIL cyc=" << cycle << "] unaccepted xcmd produced spurious outcome (ok="
                << ok << " rej=" << rej << " fault=" << int(fault) << ")\n";
      ++contract_violations;
    }
    if (!cfg_acc && cfg_rej) {
      std::cerr << "[FAIL cyc=" << cycle << "] unaccepted cfg produced spurious cfg_reject!\n";
      ++contract_violations;
    }

    if (xcmd_accepted_out) *xcmd_accepted_out = xcmd_acc;
    if (cfg_accepted_out)  *cfg_accepted_out  = cfg_acc;
  }

  void IdleCycles(int n) {
    dut.chimera_cfg_valid_i  = 0;
    dut.chimera_xcmd_valid_i = 0;
    for (int i = 0; i < n; ++i) TickChecked();
  }

  // Sustained-valid CFG write until ready accepts it.
  bool SendCfgWait(uint8_t op, uint16_t idx, uint8_t sw, uint64_t data,
                   int max_wait = 64, bool* rejected = nullptr) {
    dut.chimera_cfg_valid_i   = 1;
    dut.chimera_cfg_op_i      = op;
    dut.chimera_cfg_idx_i     = idx;
    dut.chimera_cfg_subword_i = sw;
    dut.chimera_cfg_data_i    = data;
    for (int w = 0; w < max_wait; ++w) {
      bool acc = false;
      TickChecked(nullptr, &acc);
      if (acc) {
        dut.chimera_cfg_valid_i = 0;
        if (rejected) *rejected = (dut.chimera_cfg_reject_o != 0);
        return true;
      }
    }
    dut.chimera_cfg_valid_i = 0;
    return false;
  }

  // Sustained-valid XCMD until ready accepts it; returns unique outcome.
  XcmdOutcome SendXcmdWait(uint8_t op, uint64_t arg = 0, int max_wait = 64) {
    XcmdOutcome out;
    dut.chimera_xcmd_valid_i = 1;
    dut.chimera_xcmd_op_i    = op;
    dut.chimera_xcmd_arg_i   = arg;
    for (int w = 0; w < max_wait; ++w) {
      bool acc = false;
      TickChecked(&acc, nullptr);
      if (acc) {
        dut.chimera_xcmd_valid_i = 0;
        out.ok          = (dut.chimera_xcmd_ok_o != 0);
        out.reject      = (dut.chimera_xcmd_reject_o != 0);
        out.fault       = static_cast<uint8_t>(dut.chimera_xcmd_fault_code_o);
        out.wait_cycles = w;
        return out;
      }
    }
    dut.chimera_xcmd_valid_i = 0;
    std::cerr << "[FAIL] SendXcmdWait timed out after " << max_wait << " cycles\n";
    ++contract_violations;
    return out;
  }

  bool StagePack(const PackDesc& p, uint64_t sw0_ovr, uint64_t sw1_ovr, uint64_t sw2_ovr,
                 bool use_ovr = false) {
    XcmdOutcome st = SendXcmdWait(kXcmdStage, 0);
    if (!st.ok || st.reject) return false;
    bool rej = false;
    auto wr = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) -> bool {
      if (!SendCfgWait(op, idx, sw, data, 64, &rej)) return false;
      return !rej;
    };
    if (!wr(3, 0, 0, use_ovr ? sw0_ovr : p.sw0)) return false;
    if (!wr(3, 0, 1, use_ovr ? sw1_ovr : p.sw1)) return false;
    if (!wr(3, 0, 2, use_ovr ? sw2_ovr : p.sw2)) return false;
    if (!wr(3, 0, 3, p.sw3)) return false;
    if (!wr(5, 0, 0, p.lut_ctrl)) return false;
    for (const auto& e : p.luts) {
      if (!wr(4, e.idx, 0, e.sw0)) return false;
      if (!wr(4, e.idx, 1, e.sw1)) return false;
      if (!wr(4, e.idx, 2, e.sw2)) return false;
    }
    for (size_t i = 0; i < p.pvm.size(); ++i) {
      if (!wr(1, static_cast<uint16_t>(i), 0, p.pvm[i])) return false;
    }
    for (const auto& t : p.tpls) {
      if (!wr(2, t.idx, 0, t.word)) return false;
    }
    return true;
  }

  bool WaitPackState(uint8_t target, int max_cyc = 32) {
    for (int i = 0; i < max_cyc; ++i) {
      if (dut.chimera_pack_state_o == target) return true;
      IdleCycles(1);
    }
    return (dut.chimera_pack_state_o == target);
  }
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  W4CtrlHarness h;
  h.Reset();

#ifdef VM_FETCH_DISABLED
  // Verify ENABLE_CHIMERA_VM_FETCH==0 ties every handshake/fault/status output to 0.
  int pass = 0, fail = 0;
  auto check = [&](bool cond, const char* msg) {
    if (cond) { ++pass; std::cout << "[PASS] " << msg << "\n"; }
    else      { ++fail; std::cerr << "[FAIL] " << msg << "\n"; }
  };
  h.dut.chimera_cfg_valid_i  = 1;
  h.dut.chimera_xcmd_valid_i = 1;
  h.dut.chimera_xcmd_op_i    = kXcmdStage;
  for (int i = 0; i < 4; ++i) h.RawTickNoCheck();
  check(h.dut.chimera_cfg_ready_o == 0,       "VM_OFF: cfg_ready_o == 0");
  check(h.dut.chimera_cfg_reject_o == 0,      "VM_OFF: cfg_reject_o == 0");
  check(h.dut.chimera_xcmd_ready_o == 0,      "VM_OFF: xcmd_ready_o == 0");
  check(h.dut.chimera_xcmd_ok_o == 0,         "VM_OFF: xcmd_ok_o == 0");
  check(h.dut.chimera_xcmd_reject_o == 0,     "VM_OFF: xcmd_reject_o == 0");
  check(h.dut.chimera_xcmd_fault_code_o == 0, "VM_OFF: xcmd_fault_code_o == 0");
  check(h.dut.chimera_pack_state_o == 0,      "VM_OFF: pack_state_o == 0");
  check(h.dut.chimera_pack_hash_o == 0,       "VM_OFF: pack_hash_o == 0");
  std::cout << "SUMMARY(VM_OFF): " << pass << "/" << (pass + fail) << " PASS\n";
  return fail == 0 ? 0 : 1;
#else
  const PackDesc kEbpf{
      "ebpf_pack",
      os_packs_data::ebpf_pack::kPackHash,
      os_packs_data::ebpf_pack::kManifestSw0,
      os_packs_data::ebpf_pack::kManifestSw1,
      os_packs_data::ebpf_pack::kManifestSw2,
      os_packs_data::ebpf_pack::kManifestSw3,
      os_packs_data::ebpf_pack::kLutCtrlWord,
      os_packs_data::ebpf_pack::GetLutEntries(),
      os_packs_data::ebpf_pack::GetParseVmProg(),
      os_packs_data::ebpf_pack::GetTplEntries(),
  };
  const PackDesc kDbt{
      "dbt_pack",
      os_packs_data::dbt_pack::kPackHash,
      os_packs_data::dbt_pack::kManifestSw0,
      os_packs_data::dbt_pack::kManifestSw1,
      os_packs_data::dbt_pack::kManifestSw2,
      os_packs_data::dbt_pack::kManifestSw3,
      os_packs_data::dbt_pack::kLutCtrlWord,
      os_packs_data::dbt_pack::GetLutEntries(),
      os_packs_data::dbt_pack::GetParseVmProg(),
      os_packs_data::dbt_pack::GetTplEntries(),
  };

  int pass = 0, fail = 0;
  auto check = [&](bool cond, const std::string& msg) {
    if (cond) { ++pass; std::cout << "[PASS] " << msg << "\n"; }
    else      { ++fail; std::cerr << "[FAIL] " << msg << "\n"; }
  };

  // T1: Initial ready & QUERY handshake
  check(h.dut.chimera_cfg_ready_o == 1 && h.dut.chimera_xcmd_ready_o == 1,
        "T1a: Post-reset cfg_ready_o==1 && xcmd_ready_o==1");
  {
    XcmdOutcome q = h.SendXcmdWait(kXcmdQuery, 0);
    check(q.ok && !q.reject && q.fault == 0 && q.wait_cycles == 0,
          "T1b: XCMD_QUERY completes in 1 cycle with ok=1 fault=0");
  }

  // T2: Stage + Validate + Activate Pack A (eBPF), observe PACK_QUIESCING backpressure,
  //     and test 1-CYCLE VALID PULSE while busy (zero spurious ok/reject!).
  check(h.StagePack(kEbpf, 0, 0, 0, false), "T2a: Stage eBPF pack succeeds with zero cfg_reject");
  {
    XcmdOutcome v = h.SendXcmdWait(kXcmdValidate, 0);
    check(v.ok && !v.reject && v.fault == 0, "T2b: XCMD_VALIDATE eBPF -> ok=1");
    XcmdOutcome a = h.SendXcmdWait(kXcmdActivate, 0);
    check(a.ok && !a.reject && a.fault == 0, "T2c: XCMD_ACTIVATE eBPF -> ok=1");
    check(h.dut.chimera_pack_state_o == kPackQuiescing &&
          h.dut.chimera_cfg_ready_o == 0 && h.dut.chimera_xcmd_ready_o == 0,
          "T2d: PACK_QUIESCING deasserts both cfg_ready_o and xcmd_ready_o");

    // Drive 1-cycle valid pulse for BOTH cfg and xcmd while QUIESCING
    h.dut.chimera_cfg_valid_i  = 1;
    h.dut.chimera_cfg_op_i     = 3;
    h.dut.chimera_xcmd_valid_i = 1;
    h.dut.chimera_xcmd_op_i    = kXcmdStage;
    bool xacc = true, cacc = true;
    h.TickChecked(&xacc, &cacc);
    h.dut.chimera_cfg_valid_i  = 0;
    h.dut.chimera_xcmd_valid_i = 0;
    check(!xacc && !cacc && !h.dut.chimera_xcmd_ok_o &&
          !h.dut.chimera_xcmd_reject_o && !h.dut.chimera_cfg_reject_o,
          "T2e: 1-cycle valid pulse while QUIESCING not accepted and zero spurious pulses");
    check(h.WaitPackState(kPackActive, 32) && h.dut.chimera_pack_hash_o == kEbpf.hash,
          "T2f: Pack A (eBPF) activates cleanly with exact hash 0x0FEEE733");
  }

  // T3: Sustained valid across PACK_QUIESCING (stage Pack B=DBT, ACTIVATE, then
  //     immediately hold XCMD_ENTER valid continuously across QUIESCING until accepted!)
  check(h.StagePack(kDbt, 0, 0, 0, false), "T3a: Stage DBT pack in shadow bank while eBPF active");
  {
    XcmdOutcome v = h.SendXcmdWait(kXcmdValidate, 0);
    check(v.ok && !v.reject && v.fault == 0, "T3b: XCMD_VALIDATE DBT -> ok=1");
    XcmdOutcome a = h.SendXcmdWait(kXcmdActivate, 0);
    check(a.ok && !a.reject && a.fault == 0 && h.dut.chimera_pack_state_o == kPackQuiescing,
          "T3c: XCMD_ACTIVATE DBT enters PACK_QUIESCING");
    XcmdOutcome e = h.SendXcmdWait(kXcmdEnter, 0, 32);
    check(e.ok && !e.reject && e.fault == 0 && e.wait_cycles >= 1,
          "T3d: Sustained XCMD_ENTER waited across QUIESCING (wait=" +
          std::to_string(e.wait_cycles) + " cyc) and completed uniquely with ok=1");
    check(h.dut.chimera_pack_state_o == kPackActive && h.dut.chimera_pack_hash_o == kDbt.hash,
          "T3e: Active pack flipped cleanly to DBT hash 0xF12BB9DB");
    XcmdOutcome lv = h.SendXcmdWait(kXcmdLeave, 0);
    check(lv.ok && !lv.reject, "T3f: XCMD_LEAVE succeeds cleanly");
  }

  // T4: Duplicate submit checks (duplicate VALIDATE, duplicate ACTIVATE)
  check(h.StagePack(kEbpf, 0, 0, 0, false), "T4a: Stage eBPF for duplicate-submit test");
  {
    XcmdOutcome v1 = h.SendXcmdWait(kXcmdValidate, 0);
    XcmdOutcome v2 = h.SendXcmdWait(kXcmdValidate, 0);
    check(v1.ok && !v1.reject, "T4b: First XCMD_VALIDATE succeeds");
    check(!v2.ok && v2.reject && v2.fault == kFaultBadState,
          "T4c: Duplicate XCMD_VALIDATE rejected cleanly with FAULT_CTRL_BAD_STATE(16)");
    XcmdOutcome a1 = h.SendXcmdWait(kXcmdActivate, 0);
    XcmdOutcome a2 = h.SendXcmdWait(kXcmdActivate, 0, 32);
    check(a1.ok && !a1.reject, "T4d: First XCMD_ACTIVATE succeeds");
    check(!a2.ok && a2.reject && a2.fault == kFaultBadState && a2.wait_cycles >= 1,
          "T4e: Back-to-back duplicate XCMD_ACTIVATE waited across QUIESCING then rejected(16)");
    check(h.dut.chimera_pack_state_o == kPackActive && h.dut.chimera_pack_hash_o == kEbpf.hash,
          "T4f: Active eBPF pack intact after duplicate ACTIVATE reject");
  }

  // T5: Switch interrupt (0-reload XCMD_SWITCH_BANK flip back to DBT bank + cfg/xcmd
  //     held across switch QUIESCING barrier)
  {
    XcmdOutcome sw = h.SendXcmdWait(kXcmdStageCtl, 2); // XCMD_SWITCH_BANK
    check(sw.ok && !sw.reject && h.dut.chimera_pack_state_o == kPackQuiescing,
          "T5a: XCMD_SWITCH_BANK initiates QUIESCING flip to shadow DBT bank");
    // Immediately hold XCMD_QUERY across the switch quiesce barrier
    XcmdOutcome q = h.SendXcmdWait(kXcmdQuery, 0, 32);
    check(q.ok && !q.reject && q.wait_cycles >= 1 &&
          h.dut.chimera_pack_state_o == kPackActive &&
          h.dut.chimera_pack_hash_o == kDbt.hash,
          "T5b: Switch interrupt backpressured XCMD_QUERY (" +
          std::to_string(q.wait_cycles) + " cyc) and switched cleanly to DBT 0xF12BB9DB");
  }

  // T6: Bad-pack rejections (BAD_HASH=13, CAPS_MISMATCH=14, BUDGET_EXCEEDED=15)
  //     preserving active DBT pack + clean retry to eBPF pack!
  {
    // 6a: Bad hash/verify mismatch
    check(h.StagePack(kEbpf, kEbpf.sw0 ^ 1ULL, kEbpf.sw1, kEbpf.sw2, true),
          "T6a-stage: Stage corrupted-hash manifest");
    XcmdOutcome bh = h.SendXcmdWait(kXcmdValidate, 0);
    check(!bh.ok && bh.reject && bh.fault == kFaultBadHash &&
          h.dut.chimera_pack_state_o == kPackActive &&
          h.dut.chimera_pack_hash_o == kDbt.hash,
          "T6a: Bad-hash pack rejected with FAULT_CTRL_BAD_HASH(13) & DBT active preserved");

    // 6b: Capabilities mismatch
    check(h.StagePack(kEbpf, kEbpf.sw0, kEbpf.sw1 | (1ULL << 60), kEbpf.sw2, true),
          "T6b-stage: Stage unsupported-caps manifest");
    XcmdOutcome bc = h.SendXcmdWait(kXcmdValidate, 0);
    check(!bc.ok && bc.reject && bc.fault == kFaultCaps &&
          h.dut.chimera_pack_state_o == kPackActive &&
          h.dut.chimera_pack_hash_o == kDbt.hash,
          "T6b: Unsupported-caps pack rejected with FAULT_CTRL_CAPS_MISMATCH(14) & DBT preserved");

    // 6c: Budget exceeded (cam_used > 32)
    check(h.StagePack(kEbpf, kEbpf.sw0, kEbpf.sw1, kEbpf.sw2 | 0x00FFULL, true),
          "T6c-stage: Stage over-budget manifest");
    XcmdOutcome bb = h.SendXcmdWait(kXcmdValidate, 0);
    check(!bb.ok && bb.reject && bb.fault == kFaultBudget &&
          h.dut.chimera_pack_state_o == kPackActive &&
          h.dut.chimera_pack_hash_o == kDbt.hash,
          "T6c: Over-budget pack rejected with FAULT_CTRL_BUDGET_EXCEEDED(15) & DBT preserved");

    // 6d: Clean retry of valid eBPF pack immediately after 3 consecutive bad packs!
    check(h.StagePack(kEbpf, 0, 0, 0, false), "T6d-stage: Clean retry stage valid eBPF pack");
    XcmdOutcome rv = h.SendXcmdWait(kXcmdValidate, 0);
    XcmdOutcome ra = h.SendXcmdWait(kXcmdActivate, 0);
    check(rv.ok && ra.ok && h.WaitPackState(kPackActive, 32) &&
          h.dut.chimera_pack_hash_o == kEbpf.hash,
          "T6d: Clean retry after bad packs activates eBPF 0x0FEEE733 with zero errors");
  }

  // T7: XCMD_INVALIDATE drains cleanly & backpressures during QUIESCING
  {
    XcmdOutcome inv = h.SendXcmdWait(kXcmdInvalidate, 0);
    check(inv.ok && !inv.reject && h.dut.chimera_pack_state_o == kPackQuiescing,
          "T7a: XCMD_INVALIDATE enters QUIESCING with ok=1");
    XcmdOutcome post_q = h.SendXcmdWait(kXcmdQuery, 0, 32);
    check(post_q.ok && post_q.wait_cycles >= 1 && h.dut.chimera_pack_hash_o == 0,
          "T7b: Post-invalidate QUERY waits across QUIESCING and sees cleared hash=0");
  }

  check(h.contract_violations == 0,
        "GLOBAL MONITOR: 0 contract violations across " + std::to_string(h.cycle) +
        " cycles (xcmd_acc=" + std::to_string(h.total_xcmd_accepted) +
        ", cfg_acc=" + std::to_string(h.total_cfg_accepted) +
        ", busy_wait_cyc=" + std::to_string(h.total_busy_wait_cyc) + ")");

  std::cout << "SUMMARY(VM_ON): " << pass << "/" << (pass + fail) << " PASS\n";
  return (fail == 0 && h.contract_violations == 0) ? 0 : 1;
#endif
}
