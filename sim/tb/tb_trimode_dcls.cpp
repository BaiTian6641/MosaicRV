// SPDX-License-Identifier: Apache-2.0
// Live Verilator verification of mosaic_trimode_dcls_ctrl (MR-S-DCLS Tri-Mode Pod)
#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>

#include "Vmosaic_trimode_dcls_ctrl.h"

namespace {

constexpr uint8_t FS_INDEPENDENT   = 0b0000000;
constexpr uint8_t FS_FUSED_RUN     = 0b0011110;
constexpr uint8_t FS_LOCKSTEP_SYNC = 0b0110011;
constexpr uint8_t FS_LOCKSTEP_RUN  = 0b0111000;
constexpr uint8_t FS_SAFE_FAULT    = 0b1111111;

struct Sig {
  bool ret_v = false;
  uint64_t ret_pc = 0;
  uint8_t ret_rd = 0;
  uint64_t ret_val = 0;
  bool st_v = false;
  uint64_t st_addr = 0;
  uint64_t st_data = 0;
  uint8_t st_strb = 0;
  bool csr_we = false;
  uint16_t csr_addr = 0;
  uint64_t csr_val = 0;
  bool trap_v = false;
  uint8_t trap_cause = 0;
  bool oob = false;
};

struct Harness {
  Vmosaic_trimode_dcls_ctrl dut;
  int checks = 0;
  int errors = 0;

  void Check(bool ok, const std::string& msg) {
    ++checks;
    if (!ok) {
      std::fprintf(stderr, "[FAIL] %s\n", msg.c_str());
      ++errors;
    }
  }

  void ClearInputs() {
    dut.fuse_req_i = 0;
    dut.split_req_i = 0;
    dut.lockstep_req_i = 0;
    dut.lockstep_exit_req_i = 0;
    dut.lockstep_hard_lock_i = 0;
    dut.sw_coop_ack_i = 0;
    dut.pending_obligations_i = 0;
    dut.h0_asid_i = 1;
    dut.h1_asid_i = 1;
    dut.s0_inflight_busy_i = 0;
    dut.s1_inflight_busy_i = 0;
    dut.sync_state_done_i = 0;
    dut.pod_irq_vec_i = 0;
    dut.pod_mtime_i = 0;
    dut.pod_imem_rsp_v_i = 0;
    dut.pod_imem_rsp_data_i = 0;
    dut.pod_dmem_rsp_v_i = 0;
    dut.pod_dmem_rsp_data_i = 0;
    DriveS0(Sig{});
    DriveS1(Sig{});
    dut.ecc_dbe_i = 0;
    dut.selftest_en_i = 0;
    dut.inj_err_i = 0;
    dut.inj_field_sel_i = 0;
    dut.inj_fsm_seu_i = 0;
  }

  void DriveS0(const Sig& s) {
    dut.s0_retire_valid_i = s.ret_v;
    dut.s0_retire_pc_i    = s.ret_pc;
    dut.s0_retire_rd_i    = s.ret_rd;
    dut.s0_retire_val_i   = s.ret_val;
    dut.s0_store_valid_i  = s.st_v;
    dut.s0_store_addr_i   = s.st_addr;
    dut.s0_store_data_i   = s.st_data;
    dut.s0_store_strb_i   = s.st_strb;
    dut.s0_csr_we_i       = s.csr_we;
    dut.s0_csr_addr_i     = s.csr_addr;
    dut.s0_csr_val_i      = s.csr_val;
    dut.s0_trap_valid_i   = s.trap_v;
    dut.s0_trap_cause_i   = s.trap_cause;
    dut.s0_chimera_oob_i  = s.oob;
  }

  void DriveS1(const Sig& s) {
    dut.s1_retire_valid_i = s.ret_v;
    dut.s1_retire_pc_i    = s.ret_pc;
    dut.s1_retire_rd_i    = s.ret_rd;
    dut.s1_retire_val_i   = s.ret_val;
    dut.s1_store_valid_i  = s.st_v;
    dut.s1_store_addr_i   = s.st_addr;
    dut.s1_store_data_i   = s.st_data;
    dut.s1_store_strb_i   = s.st_strb;
    dut.s1_csr_we_i       = s.csr_we;
    dut.s1_csr_addr_i     = s.csr_addr;
    dut.s1_csr_val_i      = s.csr_val;
    dut.s1_trap_valid_i   = s.trap_v;
    dut.s1_trap_cause_i   = s.trap_cause;
    dut.s1_chimera_oob_i  = s.oob;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void ColdReset() {
    ClearInputs();
    dut.safety_rst_n_i = 0;
    Tick(); Tick();
    dut.safety_rst_n_i = 1;
    dut.eval();
  }

  void EnterLockstep(bool hard_lock) {
    dut.lockstep_req_i = 1;
    dut.lockstep_hard_lock_i = hard_lock ? 1 : 0;
    Tick();
    dut.lockstep_req_i = 0;
    Check(dut.fsm_state_code_o == FS_LOCKSTEP_SYNC, "Entered FS_LOCKSTEP_SYNC");
    Check(dut.irq_mask_o == 1, "IRQs masked during FS_LOCKSTEP_SYNC");
    int s0_rst_cyc = -1, s1_rst_cyc = -1;
    for (int cyc = 0; cyc < 8 && dut.fsm_state_code_o == FS_LOCKSTEP_SYNC; ++cyc) {
      dut.sync_state_done_i = (cyc >= 4) ? 1 : 0;
      dut.eval();
      if (dut.s0_uarch_rst_o) s0_rst_cyc = cyc;
      if (dut.s1_uarch_rst_o) s1_rst_cyc = cyc;
      Tick();
    }
    dut.sync_state_done_i = 0;
    dut.lockstep_hard_lock_i = 0;
    Check(s0_rst_cyc >= 0 && s1_rst_cyc == s0_rst_cyc + 2,
          "Staggered S0/S1 uarch soft reset skew == 2 cycles");
    Check(dut.fsm_state_code_o == FS_LOCKSTEP_RUN, "Entered FS_LOCKSTEP_RUN");
    Check(dut.l0_snoop_en_o == 0 && dut.l0_lockstep_mode_o == 1,
          "Tile-L0 isolated with cross-slice snoop disabled in lockstep");
  }
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Harness h;

  // 1. Mode 0 (SPLIT) -> Mode 1 (FUSED) -> Mode 0 (SPLIT)
  h.ColdReset();
  h.Check(h.dut.fsm_state_code_o == FS_INDEPENDENT && h.dut.active_mode_o == 0,
          "Reset into SPLIT (FS_INDEPENDENT)");
  h.Check(h.dut.l0_snoop_en_o == 1 && h.dut.bus_clamp_o == 0,
          "SPLIT enables cross-slice L0 snoop and unclamped bus");

  // Reject fuse on ASID mismatch
  h.dut.h0_asid_i = 1; h.dut.h1_asid_i = 2;
  h.dut.fuse_req_i = 1; h.dut.sw_coop_ack_i = 1;
  h.Tick();
  h.Check(h.dut.fsm_state_code_o == FS_INDEPENDENT && h.dut.protocol_reject_o == 1,
          "FUSE rejected on ASID mismatch");

  // Valid SPLIT -> FUSED transition
  h.dut.h1_asid_i = 1;
  h.Tick(); h.dut.fuse_req_i = 0;
  h.Tick(); h.Tick();
  h.Check(h.dut.fsm_state_code_o == FS_FUSED_RUN && h.dut.active_mode_o == 1,
          "Transitioned cleanly SPLIT -> FUSED");

  // FUSED -> SPLIT transition
  h.dut.split_req_i = 1;
  h.Tick(); h.dut.split_req_i = 0;
  h.Tick(); h.Tick();
  h.Check(h.dut.fsm_state_code_o == FS_INDEPENDENT,
          "Transitioned cleanly FUSED -> SPLIT");

  // 2. Mode 0 (SPLIT) -> Mode 2 (LOCKSTEP, D=2 temporal stagger), 512 randomized cycles
  h.EnterLockstep(false);
  std::deque<Sig> q_sig(2, Sig{});
  std::deque<uint64_t> q_mt(2, 0);
  uint64_t rng = 0xCAFEBABE12345678ULL;
  auto next_rng = [&]() { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; };
  int stores_published = 0;
  uint8_t prev_dr = h.dut.err_dr_o;
  int dr_toggles = 0;

  for (int c = 0; c < 512; ++c) {
    uint64_t r = next_rng();
    Sig s{};
    s.ret_v      = (r & 1u) != 0;
    s.ret_pc     = 0x80000000ULL + ((r >> 4) & 0xFFFCULL);
    s.ret_rd     = (r >> 20) & 0x1Fu;
    s.ret_val    = next_rng();
    s.st_v       = ((r >> 1) & 1u) != 0;
    s.st_addr    = 0x90000000ULL + ((r >> 25) & 0xFFF8ULL);
    s.st_data    = next_rng();
    s.st_strb    = 0xFFu;
    s.csr_we     = ((r >> 2) & 7u) == 0;
    s.csr_addr   = 0x300u;
    s.csr_val    = r;
    s.trap_v     = ((r >> 5) & 31u) == 0;
    s.trap_cause = 5;
    s.oob        = ((r >> 10) & 63u) == 0;

    uint64_t mt = 1000ULL + c;
    h.dut.pod_mtime_i = mt;
    h.DriveS0(s);
    h.DriveS1(q_sig.front());
    h.dut.eval();

    if (c >= 2) {
      h.Check(h.dut.s1_mtime_o == q_mt.front(), "D=2 upstream mtime stagger exact");
      h.Check(((h.dut.err_dr_o == 1) || (h.dut.err_dr_o == 2)),
              "TSC dual-rail healthy codeword in lockstep");
      if (h.dut.err_dr_o != prev_dr) ++dr_toggles;
      prev_dr = h.dut.err_dr_o;
      if (q_sig.front().st_v) {
        h.Check(h.dut.ext_store_valid_o == 1 && h.dut.ext_store_addr_o == q_sig.front().st_addr &&
                    h.dut.ext_store_data_o == q_sig.front().st_data,
                "Matched lockstep store published cleanly");
        ++stores_published;
      } else {
        h.Check(h.dut.ext_store_valid_o == 0, "No spurious store publish");
      }
    }
    q_sig.push_back(s); q_sig.pop_front();
    q_mt.push_back(mt); q_mt.pop_front();
    h.Tick();
  }
  h.Check(stores_published > 200 && dr_toggles > 400,
          "512-cycle D=2 lockstep stream & dual-rail heartbeat verified");

  // 3. Drain final D=2 staggered signatures & Soft Exit LOCKSTEP -> SPLIT
  for (int d = 0; d < 2; ++d) {
    h.DriveS0(Sig{});
    h.DriveS1(q_sig.front());
    q_sig.push_back(Sig{}); q_sig.pop_front();
    h.Tick();
  }
  h.DriveS0(Sig{});
  h.DriveS1(Sig{});
  h.dut.lockstep_exit_req_i = 1;
  h.Tick(); h.dut.lockstep_exit_req_i = 0;
  h.Tick();
  h.Check(h.dut.fsm_state_code_o == FS_INDEPENDENT,
          "Soft exit LOCKSTEP -> SPLIT succeeded when unlocked");
  h.Check(h.dut.o_lockstep_cyc_o >= 514, "Lockstep cycle counter incremented cleanly");

  // 3b. FUSED -> LOCKSTEP safe barrier round-trip (FUSED -> SPLIT_DRAIN -> RESTORE -> SPLIT -> LOCKSTEP)
  h.dut.h0_asid_i = 1; h.dut.h1_asid_i = 1;
  h.dut.fuse_req_i = 1; h.dut.sw_coop_ack_i = 1;
  h.Tick(); h.dut.fuse_req_i = 0;
  h.Tick(); h.Tick();
  h.Check(h.dut.fsm_state_code_o == FS_FUSED_RUN, "Re-entered FUSED before FUSED->LOCKSTEP test");
  h.dut.lockstep_req_i = 1;
  h.Tick(); h.Tick(); h.Tick();  // SPLIT_DRAIN -> RESTORE -> INDEPENDENT
  h.Check(h.dut.fsm_state_code_o == FS_INDEPENDENT, "FUSED->LOCKSTEP cleanly drained through SPLIT");
  h.dut.lockstep_req_i = 0;

  // 4. Hard-Lock Immutability Test
  h.EnterLockstep(true);
  h.Check(h.dut.lockstep_locked_o == 1, "Hard lock latched");
  h.dut.lockstep_exit_req_i = 1;
  h.Tick(); h.dut.lockstep_exit_req_i = 0;
  h.Check(h.dut.fsm_state_code_o == FS_LOCKSTEP_RUN && h.dut.protocol_reject_o == 1,
          "Hard lock blocked lockstep exit request");

  // 4b. Online BIST selftest_en_i triggers even when retire/store valid are 0
  h.ColdReset();
  h.EnterLockstep(false);
  h.Tick(); h.Tick();  // Prime D=2 hold buffer with idle signatures
  h.dut.selftest_en_i = 1;
  h.dut.inj_err_i = 1;
  h.dut.eval();
  h.Check(h.dut.bus_clamp_o == 1 && h.dut.safe_fault_o == 1 &&
              (h.dut.err_dr_o == 0 || h.dut.err_dr_o == 3),
          "Online BIST selftest detected with idle slices");
  h.Tick();
  h.dut.selftest_en_i = 0; h.dut.inj_err_i = 0;
  h.Check(h.dut.fsm_state_code_o == FS_SAFE_FAULT && (h.dut.fault_cause_mask_o & 0x1u) != 0,
          "Online BIST selftest latched FS_SAFE_FAULT and cause bit 0");

  // 5. Exhaustive 10-Channel Fault Injection (All 8 fields + Hsiao DBE + FSM SEU)
  int escaped_stores = 0;
  for (int ch = 0; ch < 10; ++ch) {
    h.ColdReset();
    h.EnterLockstep(false);
    Sig live{};
    live.ret_v = true; live.ret_pc = 0x80001000ULL + ch * 4; live.ret_rd = 5; live.ret_val = 0x11223344ULL;
    live.st_v = true; live.st_addr = 0x90002000ULL; live.st_data = 0xDEADBEEFCAFE0000ULL + ch; live.st_strb = 0xFF;
    live.csr_we = true; live.csr_addr = 0x7C1; live.csr_val = 1;
    live.trap_v = true; live.trap_cause = 5; live.oob = false;
    // Prime D=2 pipeline
    h.DriveS0(live); h.DriveS1(Sig{}); h.Tick();
    h.DriveS0(live); h.DriveS1(Sig{}); h.Tick();
    // Cycle 2: S0_delayed == live, S1 == live + injected fault on channel `ch`!
    h.DriveS0(live); h.DriveS1(live);
    if (ch < 8) {
      h.dut.inj_err_i = 1;
      h.dut.inj_field_sel_i = ch;
    } else if (ch == 8) {
      h.dut.ecc_dbe_i = 1;
    } else {
      h.dut.inj_fsm_seu_i = 1;
    }
    h.dut.eval();
    if (h.dut.ext_store_valid_o) ++escaped_stores;
    h.Check(h.dut.ext_store_valid_o == 0 && h.dut.bus_clamp_o == 1 &&
                (h.dut.err_dr_o == 0 || h.dut.err_dr_o == 3),
            "Channel " + std::to_string(ch) + " 0-cycle bus clamp & dual-rail alarm");
    h.Tick();
    h.dut.inj_err_i = 0; h.dut.ecc_dbe_i = 0; h.dut.inj_fsm_seu_i = 0;
    h.dut.eval();
    h.Check(h.dut.fsm_state_code_o == FS_SAFE_FAULT && h.dut.safe_fault_o == 1 && h.dut.bus_clamp_o == 1,
            "Channel " + std::to_string(ch) + " latched into FS_SAFE_FAULT");
    // Verify sticky fault survives normal requests without cold reset
    h.dut.split_req_i = 1; h.dut.lockstep_exit_req_i = 1;
    h.Tick();
    h.Check(h.dut.fsm_state_code_o == FS_SAFE_FAULT && h.dut.ext_store_valid_o == 0,
            "Channel " + std::to_string(ch) + " remains fail-safe latched until cold reset");
  }
  h.Check(escaped_stores == 0, "ZERO corrupted stores escaped across all 10 fault channels");

  std::printf("[tb_trimode_dcls] checks=%d errors=%d stores_pub=%d dr_toggles=%d escaped=%d %s\n",
              h.checks, h.errors, stores_published, dr_toggles, escaped_stores,
              h.errors == 0 ? "PASS" : "FAIL");
  return h.errors == 0 ? 0 : 1;
}
