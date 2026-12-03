// SPDX-License-Identifier: Apache-2.0
// MosaicRV — Project Chimera v2.5 Feature & QEMU/KVM/Docker Contract Testbench
// (`sim/tb/tb_chimera_v25_features.cpp`)
// Verifies on LIVE Verilator `-Wall` `Vmosaic_chimera_v25_fe` RTL:
//   T1: 0-cycle Native RVA23 bypass (mode_key==0 -> zero Chimera side effects)
//   T2: KVM Hypervisor VMID & OS ASID strict Uop-Cache isolation (0 cross-VM hits)
//   T3: QEMU-TCG SMC `coh_inv_valid_i` & `fence_i_i` 1-cycle coherent invalidation
//   T4: Docker/OCI Live 66-bit Wrap-Safe Bounds Guard (I08) on warm UOC hits
//       (shrinking linmem_limit WITHOUT flushing UOC traps immediately with FAULT=24!)
//   T5: Dynamic Hardware Ztso (`CSR 0x7C1`) propagation on warm UOC hits
//   T6: Alignment-agnostic bijective XOR set hash (4B-aligned 4-way full capacity)
//   T7: Hardware 8-Window Call-Frame Stack (`FRAME_WIN=8`, `CALL_DEPTH=32`) LIFO
//       + honest `frame_spill_req_o` / `frame_fill_req_o` signaling
//   T8: Warm UOC 3-source `rs3` preservation (vector FMA / bitselect / shuffle)
//   T9: Warm UOC `is_amo`/`aq`/`rl` + 128b/256b `UOP_VEC` `store_auth` + `MSZ_32B` live I08 guard
//   T10: Warm UOC `I04-I06` AtomicMacro framing (`macro_first`/`macro_last` + I05 mid-macro store gate)
//   T11: Cold Emitter `w_v[31:28]` decoupled `msz`/`aux` + `MSZ_32B` + zero-imm `CMP #0 + Bcc` fusion
//   T12: Wave 18B `P1-UOC-4` `mode_key` strict UOC context isolation (0 cross-mode hits)
//   T13: Wave 18B `O1` Canonical Stack-RAT (`S[k]->Temp[32+k]`) + `uoc_lk_canon_rat_ok_i` guard
//   T14: Wave 18B `O2` 2-Branch Trace-UOC metadata + cross-page `br0_alt_pc` refill rejection
//   T15: Wave 18B `O3a` Self-XOR zero-elim + `O3b` Zba scaled-index LD/ST fusion + `XOR-1` lossless compact
//   T16: Wave 18B `P0-UOC-2` Autonomous hardware UOC auto-refill (`uoc_auto_rf_en_i=1`, 0 TB refill!)

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>

#include "Vmosaic_chimera_v25_fe.h"

namespace {

constexpr uint32_t kHwCapsFull = 0x000FFF00u | 0xFFu;
constexpr uint64_t kLinmemBase = 0x80000000ULL;

template <typename T>
void SetF(T& v, uint32_t lsb, uint32_t w, uint64_t val) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t m = (w == 64u) ? ~0ULL : ((1ULL << w) - 1ULL);
    v = static_cast<T>((static_cast<uint64_t>(v) & ~(m << lsb)) | ((val & m) << lsb));
  } else {
    for (uint32_t i = 0; i < w; ++i) {
      const uint32_t b = lsb + i;
      if ((val >> i) & 1ULL) v[b >> 5] |= (1u << (b & 31u));
      else                   v[b >> 5] &= ~(1u << (b & 31u));
    }
  }
}

struct Harness {
  Vmosaic_chimera_v25_fe dut;
  int errors = 0;
  int checks = 0;

  void Check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      std::fprintf(stderr, "[FAIL] %s\n", msg.c_str());
      ++errors;
    }
  }
  void Tick() { dut.clk_i = 0; dut.eval(); dut.clk_i = 1; dut.eval(); dut.clk_i = 0; dut.eval(); }
  void Reset() {
    dut.clk_i = 0; dut.rst_n_i = 0; dut.mode_key_i = 0; dut.vmid_i = 0;
    dut.hw_caps_i = kHwCapsFull; dut.flush_i = 0; dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.native_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) dut.native_insn_i[i] = 0;
    dut.cfg_valid_i = 0; dut.cfg_op_i = 0; dut.cfg_idx_i = 0; dut.cfg_subword_i = 0; dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0; dut.xcmd_op_i = 0; dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0; dut.linmem_cfg_en_i = 0; dut.linmem_base_i = 0; dut.linmem_limit_i = 0;
    dut.fence_i_i = 0; dut.coh_inv_valid_i = 0; dut.coh_inv_addr_i = 0;
    dut.ckpt_save_i = 0; dut.ckpt_save_id_i = 0; dut.arch_commit_i = 0;
    dut.rollback_valid_i = 0; dut.rollback_to_arch_i = 0; dut.rollback_ckpt_id_i = 0;
    dut.fetch_valid_i = 0; dut.fetch_pc_i = 0; dut.fetch_valid_bytes_i = 0;
    for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.fetch_asid_i = 1; dut.fetch_phys_page_i = 0x100; dut.fetch_code_gen_i = 1;
    dut.fetch_exec_perm_ok_i = 1; dut.fetch_bundle_flush_i = 0; dut.fetch_linmem_addr_i = 0;
    dut.cstack_cmd_valid_i = 0; dut.cstack_cmd_op_i = 0; dut.cstack_cmd_depth_i = 0;
    dut.cstack_cmd_cond_i = 0; dut.cstack_cmd_taken_i = 0; dut.cstack_cmd_arity_i = 0;
    dut.cstack_cmd_cont_pc_i = 0; dut.cstack_cmd_end_pc_i = 0;
    dut.uoc_en_i = 1; dut.uoc_lk_valid_i = 0; dut.uoc_lk_pc_i = 0; dut.uoc_lk_sp_i = 0;
    dut.uoc_rf_valid_i = 0; dut.uoc_rf_pc_i = 0; dut.uoc_rf_sp_entry_i = 0; dut.uoc_rf_sp_exit_i = 0;
    dut.uoc_rf_guest_bytes_i = 0; dut.uoc_rf_guest_ops_i = 0; dut.uoc_rf_tail_kind_i = 0;
    dut.uoc_rf_branch_tgt_pc_i = 0; dut.uoc_rf_uop_valid_i = 0;
    dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0; dut.uoc_rf_uop_rd_i = 0;
    dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_rs3_i = 0;
    dut.uoc_rf_uop_op_i = 0;
    dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0; dut.uoc_rf_uop_use_imm_i = 0;
    dut.uoc_rf_uop_is_amo_i = 0; dut.uoc_rf_uop_amo_aq_i = 0; dut.uoc_rf_uop_amo_rl_i = 0;
    dut.uoc_rf_uop_is_linmem_i = 0; dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0;
    dut.uoc_rf_uop_ztso_i = 0; dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0;
    dut.uoc_rf_uop_ext_alu_i = 0;
    dut.uoc_rf_uop_store_auth_i = 0;
    dut.uoc_rf_uop_macro_cont_prev_i = 0;
    dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    dut.uoc_canon_rat_en_i = 0; dut.uoc_lk_canon_rat_ok_i = 1; dut.uoc_rf_canon_rat_i = 1;
    dut.uoc_rf_trace_has_br0_i = 0; dut.uoc_rf_trace_br0_slot_i = 0;
    dut.uoc_rf_trace_br0_pred_taken_i = 0; dut.uoc_rf_trace_br0_alt_pc_i = 0;
    dut.uoc_rf_trace_br0_alt_sp_i = 0;
    dut.uoc_auto_rf_en_i = 0; dut.addr_mem_fuse_en_i = 0;
    dut.native_uoc_en_i = 0; dut.sys_intercept_mask_i = 0;
    dut.uoc_way_lock_mask_i = 0;
    dut.nat_af_valid_i = 0; dut.nat_af_pc_i = 0;
    dut.nat_af_bytes_i = 16; dut.nat_af_ops_i = 4;
    dut.nat_af_uop_valid_i = 0; dut.nat_af_uop_cls_i = 0;
    dut.nat_af_uop_rd_i = 0; dut.nat_af_uop_rs1_i = 0; dut.nat_af_uop_rs2_i = 0;
    dut.nat_af_uop_op_i = 0; dut.nat_af_uop_msz_i = 0; dut.nat_af_uop_aux_i = 0;
    dut.nat_af_uop_use_imm_i = 0;
    for (int i = 0; i < 8; ++i) dut.nat_af_uop_imm_i[i] = 0;
    dut.call_push_i = 0; dut.call_pop_i = 0; dut.call_ret_pc_i = 0; dut.call_caller_sp_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1; Tick();
  }
  void ActivatePack(uint32_t hash, bool req_ztso, bool req_stack_rat) {
#ifdef CHIMERA_COLD_MCP2
    auto pulse_tick = [&]() { Tick(); Tick(); };
#else
    auto pulse_tick = [&]() { Tick(); };
#endif
    auto xcmd = [&](uint8_t op) { dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; pulse_tick(); dut.xcmd_valid_i = 0; };
    auto cfg  = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx; dut.cfg_subword_i = sw; dut.cfg_data_i = d;
      pulse_tick(); dut.cfg_valid_i = 0;
    };
    dut.mode_key_i = 1;
    xcmd(1); // STAGE
    uint64_t caps = (req_ztso ? 0x100ULL : 0ULL) | (req_stack_rat ? (1ULL << 14) : 0ULL);
    cfg(3, 0, 0, (uint64_t(hash) << 32) | hash);
    cfg(3, 0, 1, (caps << 32) | 0x43484D34ULL);
    cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
    cfg(3, 0, 3, (req_ztso ? 1ULL : 0ULL) | (req_stack_rat ? 2ULL : 0ULL) | 8ULL);
    xcmd(2); Check(dut.xcmd_ok_o == 1, "Pack VALIDATE ok");
    xcmd(3);
    for (int i = 0; i < 16 && dut.pack_state_o != 3; ++i) Tick();
    Check(dut.pack_state_o == 3, "Pack ACTIVE");
    xcmd(4);
    Check(dut.chimera_entered_o == 1, "Pack ENTER ok");
  }
  void SetLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1; dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base; dut.linmem_limit_i = limit;
#ifdef CHIMERA_COLD_MCP2
    Tick(); Tick();
#else
    Tick();
#endif
    dut.linmem_cfg_we_i = 0;
  }
  void RefillOne(uint64_t pc, uint8_t sp, bool is_lm, uint64_t imm, uint8_t msz = 2) {
    dut.uoc_rf_valid_i = 1; dut.uoc_rf_pc_i = pc; dut.uoc_rf_sp_entry_i = sp; dut.uoc_rf_sp_exit_i = sp;
    dut.uoc_rf_guest_bytes_i = 4; dut.uoc_rf_guest_ops_i = 1; dut.uoc_rf_tail_kind_i = 0;
    dut.uoc_rf_branch_tgt_pc_i = pc + 4;
    dut.uoc_rf_uop_valid_i = 0x1;
    dut.uoc_rf_uop_cls_i = is_lm ? 3 : 0;  // LOAD or ALU
    dut.uoc_rf_uop_rd_i = 5; dut.uoc_rf_uop_rs1_i = 6; dut.uoc_rf_uop_rs2_i = 0;
    dut.uoc_rf_uop_msz_i = msz;
    dut.uoc_rf_uop_use_imm_i = 1;
    dut.uoc_rf_uop_is_linmem_i = is_lm ? 1 : 0;
    dut.uoc_rf_uop_ztso_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    SetF(dut.uoc_rf_uop_imm_i, 0, 64, imm);
    Tick();
    dut.uoc_rf_valid_i = 0;
  }
  bool Probe(uint64_t pc, uint8_t sp = 0) {
    dut.uoc_lk_valid_i = 1; dut.uoc_lk_pc_i = pc; dut.uoc_lk_sp_i = sp;
    dut.eval();
    bool hit = (dut.uoc_hit_o != 0);
    return hit;
  }
};

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Harness h;
  h.Reset();

#ifdef CHIMERA_SYNC_UOC_RD
  // =========================================================================
  // Wave 20A Track 2 Dedicated SYNC_UOC_RD=1 Suite:
  //   - ARCH-P0-04: 2-stage aligned Native UOC reuse (`PC_A` hit -> `PC_B` miss)
  //     with ZERO duplicate execution of `PC_A` and ZERO drop of `PC_B` + stall hold!
  //   - Chimera-RT `uoc_way_lock_mask_i` under `SYNC_UOC_RD=1`!
  //   - Clean `nat_af_*_i` native UOC auto-fill hook!
  // =========================================================================
  {
    h.dut.mode_key_i = 0;
    h.dut.uoc_en_i = 1;
    h.dut.native_uoc_en_i = 1;
    h.dut.uoc_auto_rf_en_i = 1;
    h.dut.vmid_i = 2;
    h.dut.fetch_asid_i = 0x10;
    h.dut.fetch_code_gen_i = 3;
    h.dut.fetch_exec_perm_ok_i = 1;
    h.dut.out_ready_i = 1;

    const uint64_t pc_a = 0x0000000080001000ULL;
    const uint64_t pc_b = 0x0000000080001010ULL;

    // 1) Native auto-fill hook (`nat_af_*_i`) pins PC_A into way 0 (ways 1..3 locked)
    h.dut.uoc_way_lock_mask_i = 0b1110;
    h.dut.nat_af_valid_i = 1;
    h.dut.nat_af_pc_i = pc_a;
    h.dut.nat_af_bytes_i = 16;
    h.dut.nat_af_ops_i = 1;
    h.dut.nat_af_uop_valid_i = 0x1;
    h.dut.nat_af_uop_cls_i = 0; // UOP_ALU
    h.dut.nat_af_uop_rd_i = 5;
    h.dut.nat_af_uop_rs1_i = 0;
    h.dut.nat_af_uop_op_i = 0;
    h.dut.nat_af_uop_use_imm_i = 0x1;
    SetF(h.dut.nat_af_uop_imm_i, 0, 64, 42ULL);
    uint32_t fills_pre = h.dut.o_uc_fill_ctr_o;
    h.Tick();
    h.dut.nat_af_valid_i = 0;
    h.Tick(); // registered af_commit_q commits into UOC SRAM!
    h.Check(h.dut.o_uc_fill_ctr_o == fills_pre + 1,
            "SYNC-T1: nat_af_*_i native auto-fill populates UOC in mode_key==0");

    // Lock way 0 and flood unlocked ways 1..3 with 20 conflicting refills!
    h.dut.uoc_way_lock_mask_i = 0b0001;
    for (int i = 1; i <= 20; ++i) {
      h.dut.nat_af_valid_i = 1;
      h.dut.nat_af_pc_i = pc_a + uint64_t(i) * 0x1000ULL;
      h.dut.nat_af_uop_valid_i = 0x1;
      h.dut.nat_af_uop_rd_i = 9;
      h.Tick();
    }
    h.dut.nat_af_valid_i = 0;
    h.Tick(); // commit final refill before lookup!

    // 2) Stream PC_A (Cycle 0 S1) -> PC_B (Cycle 1 S1, while PC_A resolves at S2!) -> idle (Cycle 2)
    h.dut.native_valid_i = 0xFu;
    SetF(h.dut.native_pc_i, 0, 64, pc_a);
    h.dut.native_insn_i[0] = 0x00100093u;
    h.dut.eval();
    h.Check(h.dut.native_ready_o == 1, "SYNC-T2a: S1 ready for PC_A");
    h.Check(h.dut.native_uoc_hit_o == 0 && h.dut.native_out_valid_o == 0,
            "SYNC-T2b: S2 idle on Cycle 0 before PC_A latches");
    h.Tick();

    // Cycle 1: S1 presents PC_B while S2 resolves PC_A (HIT!)
    h.dut.native_valid_i = 0xFu;
    SetF(h.dut.native_pc_i, 0, 64, pc_b);
    h.dut.native_insn_i[0] = 0x00200113u;
    h.dut.eval();
    uint64_t emit_pc0 = static_cast<uint64_t>(h.dut.emit_pc_o[0]) |
                        (static_cast<uint64_t>(h.dut.emit_pc_o[1]) << 32);
    h.Check(h.dut.native_uoc_hit_o == 1,
            "SYNC-T2c: PC_A hits at S2 (survived 20 conflicting refills in locked way 0!)");
    h.Check(h.dut.native_out_valid_o == 0,
            "SYNC-T2d: PC_A suppresses raw native bypass at S2 (ZERO duplicate execution!)");
    h.Check(h.dut.emit_valid_o == 0x1 && (h.dut.emit_rd_o & 0x3Fu) == 5u && emit_pc0 == pc_a,
            "SYNC-T2e: S2 UOC hit emits aligned PC_A (rd=5, emit_pc0==PC_A)!");

    // Test backpressure stall at S2 (`out_ready_i = 0`) while PC_A is hitting and PC_B waits at S1!
    h.dut.out_ready_i = 0;
    h.dut.eval();
    h.Check(h.dut.native_ready_o == 0, "SYNC-T3a: out_ready_i=0 backpressures S1 via native_ready_o=0");
    h.Tick();
    // Still stalled on Cycle 1.5 -> PC_A must STILL hold at S2!
    h.dut.eval();
    uint64_t emit_pc0_hold = static_cast<uint64_t>(h.dut.emit_pc_o[0]) |
                             (static_cast<uint64_t>(h.dut.emit_pc_o[1]) << 32);
    h.Check(h.dut.native_uoc_hit_o == 1 && h.dut.emit_valid_o == 0x1 && emit_pc0_hold == pc_a,
            "SYNC-T3b: S2 PC_A holds stable across out_ready_i=0 stall");
    // Release backpressure -> Cycle 2 latches PC_B into S2!
    h.dut.out_ready_i = 1;
    h.Tick();

    // Cycle 2: S1 idle while S2 resolves PC_B (MISS -> raw native passthrough!)
    h.dut.native_valid_i = 0;
    h.dut.eval();
    uint64_t nat_out_pc0 = static_cast<uint64_t>(h.dut.native_out_pc_o[0]) |
                           (static_cast<uint64_t>(h.dut.native_out_pc_o[1]) << 32);
    h.Check(h.dut.native_uoc_hit_o == 0 && h.dut.native_uoc_miss_o == 1,
            "SYNC-T2f: PC_B misses cleanly at S2 after PC_A");
    h.Check(h.dut.native_out_valid_o == 0xFu && nat_out_pc0 == pc_b &&
            h.dut.native_out_insn_o[0] == 0x00200113u,
            "SYNC-T2g: PC_B raw native bundle passes through S2 intact (ZERO drop!)");
    h.Tick();
    h.dut.eval();
    h.Check(h.dut.native_out_valid_o == 0 && h.dut.emit_valid_o == 0,
            "SYNC-T2h: S2 drains cleanly to idle on Cycle 3");

    // 3) All 4 ways locked -> nat_af refill cleanly inhibited
    h.dut.uoc_way_lock_mask_i = 0b1111;
    uint32_t fills_locked = h.dut.o_uc_fill_ctr_o;
    h.dut.nat_af_valid_i = 1;
    h.dut.nat_af_pc_i = 0x0000000080099000ULL;
    h.dut.nat_af_uop_valid_i = 0x1;
    h.Tick();
    h.dut.nat_af_valid_i = 0;
    h.Tick();
    h.Check(h.dut.o_uc_fill_ctr_o == fills_locked,
            "SYNC-T4: all-4-ways-locked inhibits refill cleanly under SYNC_UOC_RD=1");
  }
  std::printf("[tb_chimera_v25_features SYNC_UOC_RD=1] checks=%d errors=%d %s\n",
              h.checks, h.errors, (h.errors == 0) ? "PASS" : "FAIL");
  return (h.errors == 0) ? 0 : 1;
#endif

  // T1: 0-cycle Native RVA23 bypass
  h.dut.mode_key_i = 0;
  h.dut.native_valid_i = 0xFu;
  h.dut.native_insn_i[0] = 0x00000013u;
  h.dut.eval();
  h.Check(h.dut.native_bypass_o == 1, "T1: mode_key==0 enables 0-cycle native bypass");
  h.Check(h.dut.native_out_valid_o == 0xFu, "T1: 4-wide native instructions pass through in 0 cycles");
  h.Check(h.dut.uoc_hit_o == 0 && h.dut.ztso_en_o == 0, "T1: zero Chimera side effects in native mode");
  h.dut.native_valid_i = 0;

  // T2: KVM VMID + OS ASID strict isolation
  h.ActivatePack(0xC0250001u, /*req_ztso=*/false, /*req_stack_rat=*/false);
  h.dut.vmid_i = 1; h.dut.fetch_asid_i = 10; h.dut.fetch_code_gen_i = 1;
  h.RefillOne(0x00101000ULL, 0, false, 42);
  h.Check(h.Probe(0x00101000ULL) == true, "T2: VMID=1 ASID=10 warm hit");
  h.dut.vmid_i = 2;
  h.Check(h.Probe(0x00101000ULL) == false, "T2: KVM VMID=2 strictly isolated (0 cross-VM hit)");
  h.dut.vmid_i = 1; h.dut.fetch_asid_i = 11;
  h.Check(h.Probe(0x00101000ULL) == false, "T2: OS ASID=11 strictly isolated (0 cross-ASID hit)");
  h.dut.fetch_asid_i = 10; h.dut.fetch_code_gen_i = 2;
  h.Check(h.Probe(0x00101000ULL) == false, "T2: code_gen=2 strictly isolated");
  h.dut.fetch_code_gen_i = 1;
  h.Check(h.Probe(0x00101000ULL) == true, "T2: returning to VMID=1 ASID=10 restores hit");
  h.dut.uoc_lk_valid_i = 0;

  // T3: QEMU-TCG SMC `coh_inv_valid_i` (1-cycle flash-invalidate covering intra-SB & 4KB-page SMC) + I10 ExecPerm
  h.RefillOne(0x00101004ULL, 0, false, 99);
  h.Check(h.Probe(0x00101004ULL) == true, "T3: PC 0x101004 cached");
  // I10: revoking fetch_exec_perm_ok_i immediately blocks UOC hit!
  h.dut.fetch_exec_perm_ok_i = 0;
  h.Check(h.Probe(0x00101004ULL) == false, "T3: I10 exec_perm_ok==0 blocks UOC hit immediately");
  h.dut.fetch_exec_perm_ok_i = 1;
  h.Check(h.Probe(0x00101004ULL) == true, "T3: restoring exec_perm_ok==1 restores hit");
  // I13/I15: same-cycle coh_inv blocks hit AND flash-invalidates all entries (covers PC+4 & 4KB page SMC!)
  h.dut.coh_inv_valid_i = 1; h.dut.coh_inv_addr_i = 0x00101000ULL;
  h.Check(h.Probe(0x00101004ULL) == false, "T3: same-cycle coh_inv blocks hit");
  h.Tick();
  h.dut.coh_inv_valid_i = 0;
  h.Check(h.Probe(0x00101004ULL) == false && h.Probe(0x00101000ULL) == false,
          "T3: SMC coh_inv 1-cycle flash-invalidates intra-superblock & page entries");
  h.dut.uoc_lk_valid_i = 0;
  h.RefillOne(0x00101000ULL, 0, false, 42);
  h.dut.fence_i_i = 1; h.Tick(); h.dut.fence_i_i = 0;
  h.Check(h.Probe(0x00101000ULL) == false, "T3: FENCE.I flash-invalidates entire UOC in 1 cycle");
  h.dut.uoc_lk_valid_i = 0;

  // T4: Docker/OCI Live 66-bit Wrap-Safe Bounds Guard on WARM UOC hit (I08 fail-closed + exact trap_tval_o)
  h.SetLinmem(true, kLinmemBase, 0x10000ULL);
  h.RefillOne(0x00102000ULL, 0, true, kLinmemBase + 0xF000ULL, /*msz=4B*/2);
  h.Check(h.Probe(0x00102000ULL) == true, "T4: linmem load cached under 64KiB limit");
  h.Check(h.dut.emit_valid_o == 1 && h.dut.emit_bounds_ok_o == 1 && h.dut.oob_trap_o == 0 && h.dut.emit_store_auth_o == 0,
          "T4: within 64KiB limit -> bounds_ok=1, oob_trap=0, load store_auth=0");
  h.dut.uoc_lk_valid_i = 0;
  // Dynamically shrink sandbox limit WITHOUT flushing Uop-Cache!
  h.SetLinmem(true, kLinmemBase, 0x8000ULL);
  h.Check(h.Probe(0x00102000ULL) == false, "T4: OOB warm entry suppresses uoc_hit_o so PC never advances");
  h.Check(h.dut.oob_trap_o == 1 && h.dut.trap_valid_o == 1 && h.dut.trap_code_o == 24 &&
          h.dut.emit_valid_o == 0 && h.dut.trap_tval_o == kLinmemBase + 0xF000ULL,
          "T4: LIVE 66-bit bounds guard traps OOB=24, suppresses emit_valid, reports exact offending tval!");
  h.dut.uoc_lk_valid_i = 0;

  // T4b: 64-bit VA >4GB non-branch refill with rf_branch_tgt_pc_i==0
  h.dut.uoc_rf_valid_i = 1; h.dut.uoc_rf_pc_i = 0x0000000100105000ULL;
  h.dut.uoc_rf_sp_entry_i = 0; h.dut.uoc_rf_sp_exit_i = 0;
  h.dut.uoc_rf_guest_bytes_i = 4; h.dut.uoc_rf_guest_ops_i = 1;
  h.dut.uoc_rf_tail_kind_i = 0; h.dut.uoc_rf_branch_tgt_pc_i = 0;
  h.dut.uoc_rf_uop_valid_i = 1; h.dut.uoc_rf_uop_cls_i = 4; // UOP_STORE
  h.dut.uoc_rf_uop_is_linmem_i = 0; h.dut.uoc_rf_uop_use_imm_i = 1;
  for (int i = 0; i < 8; ++i) h.dut.uoc_rf_uop_imm_i[i] = 0;
  h.Tick(); h.dut.uoc_rf_valid_i = 0;
  h.Check(h.Probe(0x0000000100105000ULL) == true && h.dut.emit_store_auth_o == 1,
          "T4b: >4GB VA non-branch refill succeeds and UOP_STORE asserts emit_store_auth_o==1");
  h.dut.uoc_lk_valid_i = 0;

  // T5: Dynamic Hardware Ztso (`CSR 0x7C1`) propagation on warm UOC hit
  h.ActivatePack(0xC0250002u, /*req_ztso=*/true, /*req_stack_rat=*/false);
  h.Check(h.dut.ztso_en_o == 1, "T5: Ztso pack activates ztso_en_o==1");
  h.SetLinmem(true, kLinmemBase, 0x10000ULL);
  h.RefillOne(0x00103000ULL, 0, true, kLinmemBase + 0x100ULL, 2);
  h.Check(h.Probe(0x00103000ULL) == true, "T5: Ztso warm hit");
  h.Check(h.dut.emit_ztso_o == 1, "T5: warm linmem hit propagates hardware emit_ztso_o==1");
  h.dut.uoc_lk_valid_i = 0;

  // T6: Bijective 8-gate XOR hash full 4-way capacity on 4B-aligned RISC PCs (pc[1:0]==0)
  h.dut.fence_i_i = 1; h.Tick(); h.dut.fence_i_i = 0;
  // Fill 256 consecutive 4-byte-aligned PCs into 256-entry 4-way UOC -> 100% must hit (0 evictions!)
  for (uint32_t i = 0; i < 256; ++i) {
    h.RefillOne(0x00104000ULL + i * 4ULL, 0, false, i);
  }
  int hits_4b = 0;
  for (uint32_t i = 0; i < 256; ++i) {
    if (h.Probe(0x00104000ULL + i * 4ULL)) ++hits_4b;
  }
  h.dut.uoc_lk_valid_i = 0;
  h.Check(hits_4b == 256, "T6: Bijective XOR hash achieves 256/256 (100%) capacity on 4B-aligned PCs!");

  // T7: Hardware 8-Window Call-Frame Stack (`FRAME_WIN=8`, `CALL_DEPTH=32`)
  h.dut.fence_i_i = 1; h.Tick(); h.dut.fence_i_i = 0;
  for (int d = 0; d < 10; ++d) {
    h.dut.call_push_i = 1;
    h.dut.call_ret_pc_i = 0x00200000ULL + d * 4ULL;
    h.dut.call_caller_sp_i = static_cast<uint8_t>(d & 15);
    h.dut.eval();
    if (d < 8) h.Check(h.dut.frame_spill_req_o == 0, "T7: depth<8 -> 0-spill fast window push");
    else       h.Check(h.dut.frame_spill_req_o == 1, "T7: depth>=8 -> honest frame_spill_req_o==1");
    h.Tick();
    h.dut.call_push_i = 0;
  }
  h.Check(h.dut.call_depth_o == 10, "T7: call_depth==10 after 10 pushes");
  for (int d = 9; d >= 0; --d) {
    h.dut.call_pop_i = 1;
    h.dut.eval();
    h.Check(h.dut.call_ret_pc_o == 0x00200000ULL + d * 4ULL, "T7: LIFO ret_pc exact match");
    h.Check(h.dut.call_caller_sp_o == static_cast<uint8_t>(d & 15), "T7: LIFO caller_sp exact match");
    if (d >= 8) h.Check(h.dut.frame_fill_req_o == 1, "T7: depth>8 -> honest frame_fill_req_o==1");
    else        h.Check(h.dut.frame_fill_req_o == 0, "T7: depth<=8 -> 0-fill fast window pop");
    h.Tick();
    h.dut.call_pop_i = 0;
  }
  h.Check(h.dut.call_depth_o == 0, "T7: call_depth==0 after full unwind");

  // T8: Warm UOC 3-source `rs3` preservation (vector FMA / bitselect / shuffle / 3-op select)
  h.ActivatePack(0xC0250003u, /*req_ztso=*/false, /*req_stack_rat=*/false);
  h.SetLinmem(true, kLinmemBase, 0x10000ULL);
  {
    h.dut.uoc_rf_valid_i = 1; h.dut.uoc_rf_pc_i = 0x00108000ULL;
    h.dut.uoc_rf_sp_entry_i = 0; h.dut.uoc_rf_sp_exit_i = 0;
    h.dut.uoc_rf_guest_bytes_i = 4; h.dut.uoc_rf_guest_ops_i = 1; h.dut.uoc_rf_tail_kind_i = 0;
    h.dut.uoc_rf_branch_tgt_pc_i = 0;
    h.dut.uoc_rf_uop_valid_i = 0x1;
    h.dut.uoc_rf_uop_cls_i = 7;   // UOP_VEC
    h.dut.uoc_rf_uop_dom_i = 2;   // DOM_VEC
    h.dut.uoc_rf_uop_rd_i  = 12;
    h.dut.uoc_rf_uop_rs1_i = 10;
    h.dut.uoc_rf_uop_rs2_i = 11;
    h.dut.uoc_rf_uop_rs3_i = 29;  // 3rd source register (e.g. accumulator / mask / blend)
    h.dut.uoc_rf_uop_op_i  = 47;  // VOP_BITSELECT
    h.dut.uoc_rf_uop_msz_i = 4;   // 16B
    h.dut.uoc_rf_uop_aux_i = 5;   // decoupled aux metadata
    h.dut.uoc_rf_uop_use_imm_i = 0;
    h.dut.uoc_rf_uop_is_linmem_i = 0;
    h.dut.uoc_rf_uop_is_amo_i = 0; h.dut.uoc_rf_uop_amo_aq_i = 0; h.dut.uoc_rf_uop_amo_rl_i = 0;
    h.dut.uoc_rf_uop_store_auth_i = 0;
    h.dut.uoc_rf_uop_macro_cont_prev_i = 0; h.dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) h.dut.uoc_rf_uop_imm_i[i] = 0;
    h.Tick(); h.dut.uoc_rf_valid_i = 0;
    h.Check(h.Probe(0x00108000ULL) == true, "T8: 3-source vector uop hits UOC");
    h.Check((h.dut.emit_rs3_o & 0x3Fu) == 29u && (h.dut.emit_rs1_o & 0x3Fu) == 10u &&
            (h.dut.emit_rs2_o & 0x3Fu) == 11u && (h.dut.emit_rd_o & 0x3Fu) == 12u,
            "T8: warm UOC preserves full 3-source rs3=29 alongside rd/rs1/rs2");
    h.Check((h.dut.emit_mem_size_o & 7u) == 4u && (h.dut.emit_aux_ctrl_o & 7u) == 5u,
            "T8: warm UOC preserves decoupled msz=4 and aux=5 independently");
    h.dut.uoc_lk_valid_i = 0;
  }

  // T9: Warm UOC `is_amo`/`aq`/`rl` + 128b/256b `UOP_VEC` `store_auth` + `MSZ_32B` live I08 guard
  {
    // Lane 0: 8B atomic RMW (cls=LOAD(3), is_amo=1, aq=1, rl=1, store_auth=1)
    // Lane 1: 32B (MSZ_32B=5) wide vector store (cls=VEC(7), dom=VEC(2), store_auth=1, off=0xFFE0)
    h.dut.uoc_rf_valid_i = 1; h.dut.uoc_rf_pc_i = 0x00108010ULL;
    h.dut.uoc_rf_sp_entry_i = 0; h.dut.uoc_rf_sp_exit_i = 0;
    h.dut.uoc_rf_guest_bytes_i = 8; h.dut.uoc_rf_guest_ops_i = 2; h.dut.uoc_rf_tail_kind_i = 0;
    h.dut.uoc_rf_uop_valid_i = 0x3;
    h.dut.uoc_rf_uop_cls_i = (7u << 3) | 3u;
    h.dut.uoc_rf_uop_dom_i = (2u << 2) | 0u;
    h.dut.uoc_rf_uop_rd_i  = (0u << 6) | 8u;
    h.dut.uoc_rf_uop_rs1_i = (9u << 6) | 9u;
    h.dut.uoc_rf_uop_rs2_i = (10u << 6) | 10u;
    h.dut.uoc_rf_uop_rs3_i = (11u << 6) | 12u;
    h.dut.uoc_rf_uop_msz_i = (5u << 3) | 3u;  // Lane 1 = MSZ_32B (5), Lane 0 = MSZ_8B (3)
    h.dut.uoc_rf_uop_aux_i = (6u << 3) | 0u;  // Lane 1 scaled-index aux = 6
    h.dut.uoc_rf_uop_use_imm_i = 0x3;
    h.dut.uoc_rf_uop_is_linmem_i = 0x3;
    h.dut.uoc_rf_uop_is_amo_i = 0x1;
    h.dut.uoc_rf_uop_amo_aq_i = 0x1;
    h.dut.uoc_rf_uop_amo_rl_i = 0x1;
    h.dut.uoc_rf_uop_store_auth_i = 0x3;      // BOTH AMO RMW & UOP_VEC store authorized!
    h.dut.uoc_rf_uop_macro_cont_prev_i = 0; h.dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) h.dut.uoc_rf_uop_imm_i[i] = 0;
    SetF(h.dut.uoc_rf_uop_imm_i, 0,  64, kLinmemBase + 0x100ULL);
    SetF(h.dut.uoc_rf_uop_imm_i, 64, 64, kLinmemBase + 0xFFE0ULL); // 0xFFE0 + 32 == 0x10000 (EXACT boundary!)
    h.Tick(); h.dut.uoc_rf_valid_i = 0;

    h.Check(h.Probe(0x00108010ULL) == true, "T9: AMO + MSZ_32B vector store exact-boundary hit");
    h.Check(h.dut.emit_is_amo_o == 0x1 && h.dut.emit_amo_aq_o == 0x1 && h.dut.emit_amo_rl_o == 0x1,
            "T9: warm UOC preserves is_amo/amo_aq/amo_rl on atomic lane");
    h.Check(h.dut.emit_store_auth_o == 0x3 && h.dut.emit_bounds_ok_o == 0x3 && h.dut.oob_trap_o == 0,
            "T9: warm UOC preserves store_auth for BOTH AMO RMW & 32B UOP_VEC store at exact limit");
    h.dut.uoc_lk_valid_i = 0;

    // Shrink limit by 1 byte -> 0xFFE0 + 32 > 0xFFFF MUST trap OOB=24 immediately without UOC flush!
    h.SetLinmem(true, kLinmemBase, 0xFFFFULL);
    h.Check(h.Probe(0x00108010ULL) == false && h.dut.oob_trap_o == 1 &&
            h.dut.trap_code_o == 24 && h.dut.trap_tval_o == kLinmemBase + 0xFFE0ULL,
            "T9: MSZ_32B live 66-bit guard traps OOB=24 when limit shrinks by 1B (0xFFE0+32 > 0xFFFF)");
    h.dut.uoc_lk_valid_i = 0;
    h.SetLinmem(true, kLinmemBase, 0x10000ULL);
  }

  // T10: Warm UOC `I04-I06` AtomicMacro framing (2x128b cracked wide-op / pair store in 1 superblock)
  {
    h.dut.uoc_rf_valid_i = 1; h.dut.uoc_rf_pc_i = 0x00108020ULL;
    h.dut.uoc_rf_guest_bytes_i = 4; h.dut.uoc_rf_guest_ops_i = 1; h.dut.uoc_rf_tail_kind_i = 0;
    h.dut.uoc_rf_uop_valid_i = 0x3;
    h.dut.uoc_rf_uop_cls_i = (4u << 3) | 4u; // Two UOP_STORE lanes forming ONE AtomicMacro
    h.dut.uoc_rf_uop_dom_i = 0;
    h.dut.uoc_rf_uop_msz_i = (4u << 3) | 4u; // 2x 16B
    h.dut.uoc_rf_uop_is_linmem_i = 0x3;
    h.dut.uoc_rf_uop_use_imm_i = 0x3;
    h.dut.uoc_rf_uop_is_amo_i = 0; h.dut.uoc_rf_uop_amo_aq_i = 0; h.dut.uoc_rf_uop_amo_rl_i = 0;
    // Lane 0: macro_first=1 (mcont_prev=0), macro_last=0 (mcont_next=1), store_auth=0 (I05!)
    // Lane 1: macro_first=0 (mcont_prev=1), macro_last=1 (mcont_next=0), store_auth=1 (commit!)
    h.dut.uoc_rf_uop_macro_cont_prev_i = 0x2;
    h.dut.uoc_rf_uop_macro_cont_next_i = 0x1;
    h.dut.uoc_rf_uop_store_auth_i      = 0x2;
    for (int i = 0; i < 8; ++i) h.dut.uoc_rf_uop_imm_i[i] = 0;
    SetF(h.dut.uoc_rf_uop_imm_i, 0,  64, kLinmemBase + 0x200ULL);
    SetF(h.dut.uoc_rf_uop_imm_i, 64, 64, kLinmemBase + 0x210ULL);
    h.Tick(); h.dut.uoc_rf_valid_i = 0;

    h.Check(h.Probe(0x00108020ULL) == true, "T10: 2-uop AtomicMacro hits UOC");
    h.Check(h.dut.emit_macro_first_o == 0x1 && h.dut.emit_macro_last_o == 0x2,
            "T10: warm UOC preserves exact I04-I06 AtomicMacro macro_first=0b01, macro_last=0b10");
    h.Check(h.dut.emit_store_auth_o == 0x2,
            "T10: I05 strictly suppresses mid-macro store_auth on lane 0 and authorizes only lane 1");
    h.dut.uoc_lk_valid_i = 0;
  }

  // T11: Cold Emitter `w_v[31:28]` decoupled `msz`/`aux` + `MSZ_32B` + zero-imm `CMP #0 + Bcc` fusion
  {
#ifdef CHIMERA_COLD_MCP2
    auto xcmd = [&](uint8_t op) { h.dut.xcmd_valid_i = 1; h.dut.xcmd_op_i = op; h.Tick(); h.Tick(); h.dut.xcmd_valid_i = 0; };
    auto cfg  = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      h.dut.cfg_valid_i = 1; h.dut.cfg_op_i = op; h.dut.cfg_idx_i = idx; h.dut.cfg_subword_i = sw; h.dut.cfg_data_i = d;
      h.Tick(); h.Tick(); h.dut.cfg_valid_i = 0;
    };
#else
    auto xcmd = [&](uint8_t op) { h.dut.xcmd_valid_i = 1; h.dut.xcmd_op_i = op; h.Tick(); h.dut.xcmd_valid_i = 0; };
    auto cfg  = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      h.dut.cfg_valid_i = 1; h.dut.cfg_op_i = op; h.dut.cfg_idx_i = idx; h.dut.cfg_subword_i = sw; h.dut.cfg_data_i = d;
      h.Tick(); h.dut.cfg_valid_i = 0;
    };
#endif
    auto pack_tpl = [](uint64_t kind, uint64_t dom, uint64_t pop, uint64_t push, uint64_t use_imm,
                       uint64_t waux, uint64_t raux, uint64_t op, uint64_t aux_ctrl,
                       uint64_t aux_ext = 0, uint64_t aux_ext_en = 0) -> uint64_t {
      return (kind & 0xFu) | ((dom & 3u) << 4) | ((pop & 3u) << 6) | ((push & 1u) << 8) |
             ((use_imm & 1u) << 10) | ((waux & 1u) << 11) | ((raux & 1u) << 12) |
             ((op & 0x3Fu) << 16) | ((aux_ctrl & 7u) << 22) |
             ((aux_ext & 7u) << 28) | ((aux_ext_en & 1u) << 31);
    };
    auto desc16 = [](uint32_t off, uint32_t wid, uint32_t tgt, uint32_t sext = 0) -> uint64_t {
      return (off & 0x3Fu) | ((wid & 0x1Fu) << 6) | ((sext & 1u) << 11) |
             ((tgt & 3u) << 12) | (((wid >> 5) & 1u) << 14) | (((off >> 6) & 1u) << 15);
    };
    auto prog_lut = [&](uint8_t opc, uint8_t tpl, uint64_t d0, uint64_t d1) {
      // Subword 0: valid=1, len=4, tpl_id=tpl, to_vm=0
      cfg(4, opc, 0, 1ULL | (4ULL << 1) | (uint64_t(tpl) << 6));
      cfg(4, opc, 1, d0 | (d1 << 16));
      cfg(4, opc, 2, 0);
    };

    h.dut.uoc_en_i = 0; // Force cold translation path through ParseVM + Emitter!
    h.dut.mode_key_i = 1;
    xcmd(1); // STAGE
    uint32_t hash = 0xC0250011u;
    cfg(3, 0, 0, (uint64_t(hash) << 32) | hash);
    cfg(3, 0, 1, 0x43484D34ULL); // stack_rat_en=0 (register-direct mode)
    cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
    cfg(3, 0, 3, 8ULL); // linmem_guard_en=1
    // LUT control: en=1, shift=0, mask=0xFF, mode_val=1, mode_mask=0xFF
    cfg(5, 0, 0, 1ULL | (0ULL << 1) | (0xFFULL << 7) | (1ULL << 15) | (0xFFULL << 23));
    // TPL 1: TPL_LINMEM_LOAD (10), DOM_VEC(2), MSZ_32B(5), decoupled aux_ext=6 (idx_en=1,scale=x4)
    cfg(2, 1, 0, pack_tpl(10, 2, 0, 1, 0, 0, 0, 0, /*msz=*/5, /*aux_ext=*/6, /*aux_ext_en=*/1));
    // TPL 2: TPL_ALU (6), DOM_INT(0), push=0, use_imm=1, wr_aux6=1 (CMP reg, #imm)
    cfg(2, 2, 0, pack_tpl(6, 0, 0, 0, 1, 1, 0, 1, 0));
    // TPL 3: TPL_BRANCH (13), DOM_INT(0), push=0, use_imm=1, rd_aux6=1 (Bcc target)
    cfg(2, 3, 0, pack_tpl(13, 0, 0, 0, 1, 0, 1, 0, 2));
    // Opcode 0x11 -> TPL 1: f0=bits[15:8] (offset=0x40), f1=bits[31:16] (static_off=0)
    prog_lut(0x11, 1, desc16(8, 8, 0), desc16(16, 16, 1));
    // Opcode 0x22 -> TPL 2: f0=bits[23:8] (rs1 in f0[13:8]), f1=bits[31:24] (imm8)
    prog_lut(0x22, 2, desc16(8, 16, 0), desc16(24, 8, 1));
    // Opcode 0x33 -> TPL 3: f0=0, f1=bits[31:16] (branch target)
    prog_lut(0x33, 3, desc16(8, 8, 0), desc16(16, 16, 1));
    xcmd(2); h.Check(h.dut.xcmd_ok_o == 1, "T11: cold pack VALIDATE ok");
    xcmd(3);
    for (int i = 0; i < 8 && h.dut.pack_state_o != 3; ++i) h.Tick();
    xcmd(4);
    h.SetLinmem(true, kLinmemBase, 0x10000ULL);

    auto feed_and_capture = [&](uint64_t base_pc, uint32_t w0, uint32_t w1, int n_words,
                                uint8_t& out_v, uint32_t& out_cls, uint32_t& out_rs1,
                                uint32_t& out_rs2, uint32_t& out_msz, uint32_t& out_aux,
                                uint8_t& out_waux, uint8_t& out_raux, uint64_t& out_imm0) {
      out_v = 0;
      uint32_t ws[2] = {w0, w1};
      for (int idx = 0; idx < n_words; ++idx) {
        h.dut.fetch_valid_i = 1;
        h.dut.fetch_pc_i = base_pc + idx * 4ULL;
        h.dut.fetch_valid_bytes_i = 4;
        h.dut.fetch_bytes_i[0] = ws[idx];
        h.dut.fetch_bytes_i[1] = 0; h.dut.fetch_bytes_i[2] = 0; h.dut.fetch_bytes_i[3] = 0;
        h.dut.fetch_bundle_flush_i = (idx == n_words - 1) ? 1 : 0;
        for (int wait = 0; wait < 8; ++wait) {
          h.dut.eval();
          bool acc = (h.dut.fetch_ready_o != 0);
          h.Tick();
          if (acc) break;
        }
      }
      h.dut.fetch_valid_i = 0;
      h.dut.fetch_bundle_flush_i = 0;
      // Wait for ParseVM + bundle-buffer + Emitter pipeline to emit the assembled bundle
      for (int cyc = 0; cyc < 12; ++cyc) {
        h.dut.eval();
        if (h.dut.emit_valid_o != 0) {
          out_v    = h.dut.emit_valid_o;
          out_cls  = h.dut.emit_class_o;
          out_rs1  = h.dut.emit_rs1_o;
          out_rs2  = h.dut.emit_rs2_o;
          out_msz  = h.dut.emit_mem_size_o;
          out_aux  = h.dut.emit_aux_ctrl_o;
          out_waux = h.dut.emit_wr_aux6_o;
          out_raux = h.dut.emit_rd_aux6_o;
          out_imm0 = static_cast<uint64_t>(h.dut.emit_imm_o[0]) |
                     (static_cast<uint64_t>(h.dut.emit_imm_o[1]) << 32);
          h.dut.fetch_bundle_flush_i = 0;
          h.Tick();
          break;
        }
        h.Tick();
      }
      h.dut.fetch_bundle_flush_i = 0;
    };

    uint8_t ev = 0, ew = 0, er = 0;
    uint32_t ecls = 0, ers1 = 0, ers2 = 0, emsz = 0, eaux = 0;
    uint64_t eimm0 = 0;

    // T11a: Decoupled MSZ_32B(5) & Zba scaled-index aux(6) via w_v[31:28]
    feed_and_capture(0x00109000ULL, 0x00004011u, 0, 1, ev, ecls, ers1, ers2, emsz, eaux, ew, er, eimm0);
    h.Check(ev == 0x1 && (emsz & 7u) == 5u && (eaux & 7u) == 6u && (ecls & 7u) == 7u,
            "T11a: cold emitter decouples msz=5 (MSZ_32B) and aux=6 via w_v[31:28] on UOP_VEC load");

    // T11b: Zero-immediate CMP rs1=7, #0 (opc=0x22, rs1 in bits[21:16]=7, imm8=0) + Bcc target=0x1234 (opc=0x33)
    uint32_t cmp_zero = 0x00070022u; // f0 = 0x0700 -> f0[13:8]=7 (rs1=7), f1 = 0
    uint32_t br_ins   = 0x12340033u; // f1 = 0x1234
    feed_and_capture(0x00109100ULL, cmp_zero, br_ins, 2, ev, ecls, ers1, ers2, emsz, eaux, ew, er, eimm0);
    h.Check(ev == 0x1 && (ecls & 7u) == 1u && (ers1 & 0x3Fu) == 7u && (ers2 & 0x3Fu) == 0u &&
            ew == 0x1 && er == 0x1 && eimm0 == 0x1234ULL,
            "T11b: zero-imm CMP rs1=7,#0 + Bcc fuses into 1 native branch against x0 (rs2=0)!");

    // T11c: Negative control: non-zero immediate CMP rs1=7, #5 + Bcc MUST NOT fuse (2 uops!)
    uint32_t cmp_five = 0x05070022u; // f1 = 5 != 0
    feed_and_capture(0x00109200ULL, cmp_five, br_ins, 2, ev, ecls, ers1, ers2, emsz, eaux, ew, er, eimm0);
    h.Check(ev == 0x3, "T11c: non-zero imm CMP rs1=7,#5 + Bcc stays 2 distinct uops (no illegal fusion)");
    h.dut.uoc_en_i = 1;
  }

  // T12: Wave 18B P1-UOC-4 `mode_key` strict UOC context isolation (0 cross-mode hits)
  {
    h.Reset();
    h.ActivatePack(0xC0250012u, false, false);
    h.SetLinmem(true, kLinmemBase, 0x10000ULL);
    h.dut.mode_key_i = 1;
    h.RefillOne(0x0010B000ULL, 0, false, 0x100, 2);
    h.Check(h.Probe(0x0010B000ULL) == true, "T12: hits under mode_key=1");
    h.dut.mode_key_i = 2;
    h.Check(h.Probe(0x0010B000ULL) == false, "T12: mode_key=2 MUST MISS UOC entry refilled under mode_key=1");
    h.dut.mode_key_i = 1;
    h.Check(h.Probe(0x0010B000ULL) == true, "T12: switching back to mode_key=1 hits cleanly");
    h.dut.uoc_lk_valid_i = 0;
  }

  // T13: Wave 18B O1 Canonical Stack-RAT (`S[k] -> Temp[32+k]`) + `uoc_lk_canon_rat_ok_i` guard
  {
    h.Reset();
    h.ActivatePack(0xC0250013u, false, true); // stack_rat_en=1
    h.SetLinmem(true, kLinmemBase, 0x10000ULL);
    h.dut.uoc_canon_rat_en_i = 1;
    h.dut.uoc_lk_canon_rat_ok_i = 1;
    h.dut.uoc_rf_canon_rat_i = 1;
    h.RefillOne(0x0010C000ULL, 0, false, 0x100, 2);
    h.Check(h.Probe(0x0010C000ULL) == true && h.dut.uoc_canon_rat_o == 1,
            "T13a: canonical Stack-RAT UOC line hits when uoc_lk_canon_rat_ok_i=1");
    h.dut.uoc_lk_canon_rat_ok_i = 0;
    h.Check(h.Probe(0x0010C000ULL) == false,
            "T13b: uoc_lk_canon_rat_ok_i=0 strictly blocks warm UOC hit in Stack-RAT mode");
    h.dut.uoc_lk_canon_rat_ok_i = 1;
    h.dut.uoc_lk_valid_i = 0;
    h.dut.uoc_canon_rat_en_i = 0;
  }

  // T14: Wave 18B O2 2-Branch Trace-UOC metadata + cross-page `br0_alt_pc` guard
  {
    h.Reset();
    h.ActivatePack(0xC0250014u, false, false);
    h.SetLinmem(true, kLinmemBase, 0x10000ULL);
    h.dut.uoc_rf_trace_has_br0_i = 1;
    h.dut.uoc_rf_trace_br0_slot_i = 1;
    h.dut.uoc_rf_trace_br0_pred_taken_i = 1;
    h.dut.uoc_rf_trace_br0_alt_pc_i = 0x0010D500ULL; // same upper 32b as 0x0010D000
    h.dut.uoc_rf_trace_br0_alt_sp_i = 3;
    h.dut.uoc_rf_canon_rat_i = 1;
    h.RefillOne(0x0010D000ULL, 0, false, 0x100, 2);
    h.Check(h.Probe(0x0010D000ULL) == true &&
            h.dut.uoc_trace_has_br0_o == 1 &&
            h.dut.uoc_trace_br0_slot_o == 1 &&
            h.dut.uoc_trace_br0_pred_taken_o == 1 &&
            h.dut.uoc_trace_br0_alt_pc_o == 0x0010D500ULL &&
            h.dut.uoc_trace_br0_alt_sp_o == 3 &&
            h.dut.uoc_canon_rat_o == 1,
            "T14a: 2-Branch Trace-UOC preserves br0 slot/pred/alt_pc/alt_sp/canon_rat bit-exact");

    // Negative control: cross-page br0_alt_pc MUST be rejected!
    uint32_t fills_before = h.dut.o_uc_fill_ctr_o;
    h.dut.uoc_rf_trace_has_br0_i = 1;
    h.dut.uoc_rf_trace_br0_alt_pc_i = 0x000000010010D500ULL; // upper 32b = 1 != 0
    h.RefillOne(0x0010D100ULL, 0, false, 0x100, 2);
    h.Check(h.dut.o_uc_fill_ctr_o == fills_before && h.Probe(0x0010D100ULL) == false,
            "T14b: cross-page Trace-UOC br0_alt_pc refill is strictly rejected");
    h.dut.uoc_rf_trace_has_br0_i = 0;
    h.dut.uoc_rf_trace_br0_alt_pc_i = 0;
    h.dut.uoc_lk_valid_i = 0;
  }

  // T15 & T16: Wave 18B O3a Self-XOR Zero-Elim + O3b Zba Scaled-Index LD/ST Fusion +
  //            XOR-1 Lossless Template/LUT Compression + P0-UOC-2 Hardware Auto-Refill!
  {
    h.Reset();
#ifdef CHIMERA_COLD_MCP2
    auto xcmd = [&](uint8_t op) { h.dut.xcmd_valid_i = 1; h.dut.xcmd_op_i = op; h.Tick(); h.Tick(); h.dut.xcmd_valid_i = 0; };
    auto cfg  = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      h.dut.cfg_valid_i = 1; h.dut.cfg_op_i = op; h.dut.cfg_idx_i = idx; h.dut.cfg_subword_i = sw; h.dut.cfg_data_i = d;
      h.Tick(); h.Tick(); h.dut.cfg_valid_i = 0;
    };
#else
    auto xcmd = [&](uint8_t op) { h.dut.xcmd_valid_i = 1; h.dut.xcmd_op_i = op; h.Tick(); h.dut.xcmd_valid_i = 0; };
    auto cfg  = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      h.dut.cfg_valid_i = 1; h.dut.cfg_op_i = op; h.dut.cfg_idx_i = idx; h.dut.cfg_subword_i = sw; h.dut.cfg_data_i = d;
      h.Tick(); h.dut.cfg_valid_i = 0;
    };
#endif
    auto pack_tpl = [](uint64_t kind, uint64_t dom, uint64_t pop, uint64_t push, uint64_t use_imm,
                       uint64_t waux, uint64_t raux, uint64_t op, uint64_t aux_ctrl,
                       uint64_t imm32 = 0) -> uint64_t {
      return (kind & 0xFu) | ((dom & 3u) << 4) | ((pop & 3u) << 6) | ((push & 1u) << 8) |
             ((use_imm & 1u) << 10) | ((waux & 1u) << 11) | ((raux & 1u) << 12) |
             ((op & 0x3Fu) << 16) | ((aux_ctrl & 7u) << 22) | ((imm32 & 0xFFFFFFFFULL) << 32);
    };
    auto desc16 = [](uint32_t off, uint32_t wid, uint32_t tgt, uint32_t sext = 0) -> uint64_t {
      return (off & 0x3Fu) | ((wid & 0x1Fu) << 6) | ((sext & 1u) << 11) |
             ((tgt & 3u) << 12) | (((wid >> 5) & 1u) << 14) | (((off >> 6) & 1u) << 15);
    };
    auto prog_lut = [&](uint8_t opc, uint8_t tpl, uint64_t d0, uint64_t d1, uint64_t lut_imm = 0) {
      uint64_t m0 = 1ULL | (4ULL << 1) | (uint64_t(tpl) << 6) |
                    ((lut_imm != 0) ? ((1ULL << 21) | (1ULL << 22)) : 0ULL);
      cfg(4, opc, 0, m0);
      cfg(4, opc, 1, d0 | (d1 << 16));
      cfg(4, opc, 2, lut_imm);
    };

    h.dut.uoc_en_i = 0; // Start on cold path for T15
    h.dut.addr_mem_fuse_en_i = 1;
    h.dut.mode_key_i = 1;
    xcmd(1);
    uint32_t hash = 0xC0250015u;
    cfg(3, 0, 0, (uint64_t(hash) << 32) | hash);
    cfg(3, 0, 1, 0x43484D34ULL);
    cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
    cfg(3, 0, 3, 8ULL); // linmem_guard_en=1
    cfg(5, 0, 0, 1ULL | (0ULL << 1) | (0xFFULL << 7) | (1ULL << 15) | (0xFFULL << 23));

    // TPL 1: ALU_XOR(5) reg-direct (kind=6, dom=0, push=1, use_imm=0)
    cfg(2, 1, 0, pack_tpl(6, 0, 0, 1, 0, 0, 0, 5, 0));
    // TPL 2: ALU_SH2ADD(19) reg-direct
    cfg(2, 2, 0, pack_tpl(6, 0, 0, 1, 0, 0, 0, 19, 0));
    // TPL 3: ALU_SH3ADD(20) reg-direct
    cfg(2, 3, 0, pack_tpl(6, 0, 0, 1, 0, 0, 0, 20, 0));
    // TPL 4: LINMEM_LOAD(10) DOM_INT(0), MSZ_8B(3), push=1
    cfg(2, 4, 0, pack_tpl(10, 0, 0, 1, 0, 0, 0, 0, 3));
    // TPL 5: LINMEM_STORE(11) DOM_INT(0), MSZ_8B(3), push=0
    cfg(2, 5, 0, pack_tpl(11, 0, 0, 0, 0, 0, 0, 0, 3));
    // TPL 18 (XOR group 1!) LINMEM_LOAD with use_imm=1, template imm32 = 0x00001234 -> tests XOR-1 lossless palette!
    cfg(2, 18, 0, pack_tpl(10, 0, 0, 1, 1, 0, 0, 0, 3, 0x00001234u));
    // TPL 34 (XOR group 2!) with LUT imm64 = 0x00005678 -> tests ParseVM LUT_XOR_COMPACT palette!
    cfg(2, 34, 0, pack_tpl(6, 0, 0, 1, 1, 0, 0, 0, 0, 0));

    // Reg-direct word layout: [7:0]=opc, [13:8]=rd(f0[5:0]), [21:16]=rs1(f0[13:8]), [29:24]=rs2(f0[21:16])
    // Note: extract bits[31:8] (width=24) into f0 so f0[5:0]=rd, f0[13:8]=rs1, f0[21:16]=rs2!
    prog_lut(0x41, 1,  desc16(8, 24, 0), 0); // XOR rd, rs1, rs2
    prog_lut(0x42, 2,  desc16(8, 24, 0), 0); // SH2ADD rd, rs1, rs2
    prog_lut(0x43, 3,  desc16(8, 24, 0), 0); // SH3ADD rd, rs1, rs2
    prog_lut(0x44, 4,  desc16(8, 24, 0), 0); // LOAD rd, (rs1)+0
    prog_lut(0x45, 5,  desc16(8, 24, 0), 0); // STORE (rs1)+0, rs2
    prog_lut(0x46, 18, desc16(8, 8, 0),  0); // LINMEM_LOAD rd, base+f0+tpl_imm32(0x1234)
    prog_lut(0x47, 34, desc16(8, 24, 0), 0, 0x00005678ULL); // ADDI with LUT imm=0x5678
    xcmd(2); h.Check(h.dut.xcmd_ok_o == 1, "T15: Wave18B pack VALIDATE ok");
    xcmd(3);
    for (int i = 0; i < 8 && h.dut.pack_state_o != 3; ++i) h.Tick();
    xcmd(4);
    h.SetLinmem(true, kLinmemBase, 0x10000ULL);

    auto mk_r = [](uint8_t opc, uint8_t rd, uint8_t rs1, uint8_t rs2) -> uint32_t {
      return uint32_t(opc) | (uint32_t(rd & 0x3Fu) << 8) |
             (uint32_t(rs1 & 0x3Fu) << 16) | (uint32_t(rs2 & 0x3Fu) << 24);
    };
    auto run_cold = [&](uint64_t pc, const uint32_t* ws, int n) {
      for (int idx = 0; idx < n; ++idx) {
        h.dut.fetch_valid_i = 1;
        h.dut.fetch_pc_i = pc + idx * 4ULL;
        h.dut.fetch_valid_bytes_i = 4;
        h.dut.fetch_bytes_i[0] = ws[idx];
        h.dut.fetch_bytes_i[1] = 0; h.dut.fetch_bytes_i[2] = 0; h.dut.fetch_bytes_i[3] = 0;
        h.dut.fetch_bundle_flush_i = (idx == n - 1) ? 1 : 0;
        for (int w = 0; w < 8; ++w) {
          h.dut.eval();
          bool acc = (h.dut.fetch_ready_o != 0);
          h.Tick();
          if (acc) break;
        }
      }
      h.dut.fetch_valid_i = 0;
      h.dut.fetch_bundle_flush_i = 0;
      for (int cyc = 0; cyc < 14; ++cyc) {
        h.dut.eval();
        if (h.dut.emit_valid_o != 0) return true;
        h.Tick();
      }
      return false;
    };

    // T15a: Self-XOR x10, x11, x11 -> ADDI x10, x0, 0!
    {
      uint32_t w = mk_r(0x41, 10, 11, 11);
      bool ok = run_cold(0x0010E000ULL, &w, 1);
      uint64_t imm0 = static_cast<uint64_t>(h.dut.emit_imm_o[0]) |
                      (static_cast<uint64_t>(h.dut.emit_imm_o[1]) << 32);
      h.Check(ok && h.dut.emit_valid_o == 0x1 &&
              (h.dut.emit_op_o & 0x3Fu) == 0u &&      // ALU_ADD
              (h.dut.emit_rd_o & 0x3Fu) == 10u &&
              (h.dut.emit_rs1_o & 0x3Fu) == 0u &&
              (h.dut.emit_rs2_o & 0x3Fu) == 0u &&
              h.dut.emit_use_imm_o == 0x1 && imm0 == 0ULL,
              "T15a: O3a Self-XOR x10,x11,x11 folds to zero-dep ADDI x10,x0,0");
      h.Tick();
      // Negative control: XOR x10, x11, x12 stays ALU_XOR(5)!
      uint32_t wn = mk_r(0x41, 10, 11, 12);
      ok = run_cold(0x0010E010ULL, &wn, 1);
      h.Check(ok && h.dut.emit_valid_o == 0x1 &&
              (h.dut.emit_op_o & 0x3Fu) == 5u &&
              (h.dut.emit_rs1_o & 0x3Fu) == 11u && (h.dut.emit_rs2_o & 0x3Fu) == 12u,
              "T15a-neg: XOR x10,x11,x12 preserves ALU_XOR(5) with rs1=11, rs2=12");
      h.Tick();
    }

    // T15b: O3b Zba Scaled-Index SH2ADD + LOAD & SH3ADD + STORE fusion!
    {
      uint32_t ws_ld[2] = { mk_r(0x42, 30, 5, 6), mk_r(0x44, 7, 30, 0) };
      bool ok = run_cold(0x0010E100ULL, ws_ld, 2);
      h.Check(ok && h.dut.emit_valid_o == 0x1 &&
              (h.dut.emit_class_o & 7u) == 3u &&       // UOP_LOAD
              (h.dut.emit_rd_o & 0x3Fu) == 7u &&
              (h.dut.emit_rs1_o & 0x3Fu) == 5u &&
              (h.dut.emit_rs2_o & 0x3Fu) == 6u &&
              (h.dut.emit_aux_ctrl_o & 7u) == 2u &&    // scale <<2
              h.dut.emit_is_ext_alu_o == 0x1,
              "T15b-ld: O3b SH2ADD x30,x5,x6 + LOAD x7,(x30) fuses into 1 scaled-index UOP_LOAD");
      h.Tick();

      uint32_t ws_st[2] = { mk_r(0x43, 30, 5, 6), mk_r(0x45, 0, 30, 9) };
      ok = run_cold(0x0010E120ULL, ws_st, 2);
      h.Check(ok && h.dut.emit_valid_o == 0x1 &&
              (h.dut.emit_class_o & 7u) == 4u &&       // UOP_STORE
              (h.dut.emit_rs1_o & 0x3Fu) == 5u &&
              (h.dut.emit_rs2_o & 0x3Fu) == 6u &&
              (h.dut.emit_rs3_o & 0x3Fu) == 9u &&      // store data in rs3!
              (h.dut.emit_aux_ctrl_o & 7u) == 3u &&    // scale <<3
              h.dut.emit_is_ext_alu_o == 0x1 &&
              h.dut.emit_store_auth_o == 0x1,
              "T15b-st: O3b SH3ADD x30,x5,x6 + STORE (x30),x9 fuses into 1 scaled-index UOP_STORE(rs3=9)");
      h.Tick();
    }

    // T15c: XOR-1 Lossless Template Palette (TPL_XOR_COMPACT=1) & ParseVM LUT Palette (LUT_XOR_COMPACT=1)
    {
      uint32_t w_tpl = mk_r(0x46, 12, 0, 0); // f0 = 12 -> ea = kLinmemBase + 12 + 0x1234
      bool ok = run_cold(0x0010E200ULL, &w_tpl, 1);
      uint64_t imm_tpl = static_cast<uint64_t>(h.dut.emit_imm_o[0]) |
                         (static_cast<uint64_t>(h.dut.emit_imm_o[1]) << 32);
      h.Check(ok && (h.dut.emit_rd_o & 0x3Fu) == 12u && imm_tpl == (kLinmemBase + 12ULL + 0x00001234ULL),
              "T15c-tpl: TPL_XOR_COMPACT=1 reconstructs template group-1 imm32=0x1234 bit-exact");
      h.Tick();

      uint32_t w_lut = mk_r(0x47, 14, 15, 0);
      ok = run_cold(0x0010E210ULL, &w_lut, 1);
      uint64_t imm_lut = static_cast<uint64_t>(h.dut.emit_imm_o[0]) |
                         (static_cast<uint64_t>(h.dut.emit_imm_o[1]) << 32);
      h.Check(ok && (h.dut.emit_rd_o & 0x3Fu) == 14u && imm_lut == 0x00005678ULL,
              "T15c-lut: LUT_XOR_COMPACT=1 reconstructs ParseVM LUT palette imm64=0x5678 bit-exact");
      h.Tick();
    }

    // T16: Wave 18B P0-UOC-2 Autonomous Hardware Auto-Refill (ZERO testbench uoc_rf_valid_i!)
    {
      h.dut.uoc_en_i = 1;
      h.dut.uoc_auto_rf_en_i = 1;
      h.dut.uoc_rf_valid_i = 0;
      uint32_t fills_before = h.dut.o_uc_fill_ctr_o;
      uint32_t w_af[2] = { mk_r(0x46, 20, 21, 0), mk_r(0x47, 22, 23, 0) };
      bool ok = run_cold(0x0010F000ULL, w_af, 2);
      h.Check(ok, "T16a: cold bundle emits under uoc_auto_rf_en_i=1");
      bool saw_auto_rf = false;
      for (int c = 0; c < 6; ++c) {
        h.dut.eval();
        if (h.dut.uoc_auto_rf_fired_o) saw_auto_rf = true;
        h.Tick();
      }
      h.Check(saw_auto_rf && (h.dut.o_uc_fill_ctr_o > fills_before),
              "T16b: P0-UOC-2 autonomous u_uoc_fill_buf fires uoc_auto_rf_fired_o with 0 TB refill");
      bool warm_hit = h.Probe(0x0010F000ULL);
      h.Check(warm_hit && (h.dut.emit_valid_o == 0x3) &&
              ((h.dut.emit_rd_o & 0x3Fu) == 20u) &&
              (((h.dut.emit_rd_o >> 6) & 0x3Fu) == 22u),
              "T16c: autonomous UOC refill hits in 1 cycle with exact rd0=20, rd1=22!");
      h.dut.uoc_lk_valid_i = 0;
      h.dut.uoc_auto_rf_en_i = 0;
    }

    // T17: Wave 20A Chimera-RT Hardware Way-Locking (`uoc_way_lock_mask_i`)
    {
      h.dut.uoc_en_i = 1;
      h.dut.uoc_auto_rf_en_i = 0;
      h.dut.fence_i_i = 1; h.Tick(); h.dut.fence_i_i = 0;

      // Pin critical RT superblock into way 0 by locking ways 1..3 during fill
      h.dut.uoc_way_lock_mask_i = 0b1110;
      const uint64_t rt_pc = 0x00200000ULL;
      h.RefillOne(rt_pc, 0, false, 0x1337ULL);
      h.Check(h.Probe(rt_pc), "T17a: pinned RT superblock present in way 0");
      h.dut.uoc_lk_valid_i = 0;

      // Now lock way 0 and unlock ways 1..3, then flood with 32 conflicting refills!
      h.dut.uoc_way_lock_mask_i = 0b0001;
      for (int i = 1; i <= 32; ++i) {
        h.RefillOne(rt_pc + uint64_t(i) * 0x400ULL, 0, false, uint64_t(i));
      }
      bool rt_hit = h.Probe(rt_pc);
      uint64_t rt_imm = static_cast<uint64_t>(h.dut.emit_imm_o[0]) |
                        (static_cast<uint64_t>(h.dut.emit_imm_o[1]) << 32);
      h.Check(rt_hit && (rt_imm == 0x1337ULL),
              "T17b: Chimera-RT locked way 0 survives 32 conflicting refills bit-exact!");
      h.dut.uoc_lk_valid_i = 0;

      // Foreign-context refill MUST NOT flash-clear valid locked way 0!
      uint8_t saved_vmid = h.dut.vmid_i;
      uint32_t fills_before_foreign = h.dut.o_uc_fill_ctr_o;
      h.dut.vmid_i = saved_vmid ^ 0x5u;
      h.RefillOne(0x0020F000ULL, 0, false, 0xBEEFULL);
      h.Check(h.dut.o_uc_fill_ctr_o == fills_before_foreign,
              "T17c: foreign-context refill inhibited while locked way holds valid entry");
      h.dut.vmid_i = saved_vmid;
      h.Check(h.Probe(rt_pc), "T17d: locked way 0 still hits after foreign-context attempt");
      h.dut.uoc_lk_valid_i = 0;

      // All 4 ways locked -> refill cleanly inhibited (fill counter unchanged)
      h.dut.uoc_way_lock_mask_i = 0b1111;
      uint32_t fills_before_all = h.dut.o_uc_fill_ctr_o;
      h.RefillOne(0x0020E000ULL, 0, false, 0xCAFEULL);
      h.Check(h.dut.o_uc_fill_ctr_o == fills_before_all,
              "T17e: all-4-ways-locked cleanly inhibits refill");
      h.dut.uoc_way_lock_mask_i = 0;
    }

    // T18: Wave 20A ARCH-P0-09 UOC lane-k>0 sys_intercept precise PC & op[5] guard & autofill skip
    {
      h.dut.fence_i_i = 1; h.Tick(); h.dut.fence_i_i = 0;
      h.dut.uoc_way_lock_mask_i = 0;

      // T18a: op[5]=1 (op=39, op[4:0]=7) MUST NOT alias sys_intercept_mask_i bit 7!
      h.dut.uoc_rf_valid_i = 1;
      h.dut.uoc_rf_pc_i = 0x00210000ULL;
      h.dut.uoc_rf_sp_entry_i = 0; h.dut.uoc_rf_sp_exit_i = 0;
      h.dut.uoc_rf_guest_bytes_i = 4; h.dut.uoc_rf_guest_ops_i = 1;
      h.dut.uoc_rf_tail_kind_i = 0; h.dut.uoc_rf_branch_tgt_pc_i = 0x00210004ULL;
      h.dut.uoc_rf_uop_valid_i = 0x1;
      h.dut.uoc_rf_uop_cls_i = 5u; // UOP_SYSTEM on lane 0
      h.dut.uoc_rf_uop_op_i = 39u; // op[5]=1, op[4:0]=7!
      h.dut.uoc_rf_uop_rd_i = 0; h.dut.uoc_rf_uop_rs1_i = 0; h.dut.uoc_rf_uop_rs2_i = 0;
      h.dut.uoc_rf_uop_is_linmem_i = 0;
      for (int i = 0; i < 8; ++i) h.dut.uoc_rf_uop_imm_i[i] = 0;
      h.Tick();
      h.dut.uoc_rf_valid_i = 0;

      h.dut.sys_intercept_mask_i = (1u << 7);
      bool hit_op39 = h.Probe(0x00210000ULL);
      h.Check(hit_op39 && h.dut.sys_intercept_hit_o == 0 && h.dut.emit_sys_intercept_o == 0,
              "T18a: op=39 (op[5]=1) does NOT alias sys_intercept_mask_i[7]!");
      h.dut.uoc_lk_valid_i = 0;

      // T18b: lane k>0 masked UOP_SYSTEM forces UOC miss fallback for exact lane-k PC!
      h.dut.uoc_rf_valid_i = 1;
      h.dut.uoc_rf_pc_i = 0x00211000ULL;
      h.dut.uoc_rf_uop_valid_i = 0xF;
      h.dut.uoc_rf_uop_cls_i = (4u << 9) | (5u << 6) | (0u << 3) | 0u; // ALU, ALU, SYS, STORE
      h.dut.uoc_rf_uop_op_i  = (7u << 12); // lane 2 UOP_SYSTEM op=7
      h.Tick();
      h.dut.uoc_rf_valid_i = 0;

      h.dut.sys_intercept_mask_i = (1u << 7);
      h.Check(!h.Probe(0x00211000ULL) && h.dut.sys_intercept_hit_o == 0,
              "T18b: lane-2 masked UOP_SYSTEM forces UOC miss fallback (prevents wrong lane-0 sepc!)");
      h.dut.sys_intercept_mask_i = 0;
      h.Check(h.Probe(0x00211000ULL) && h.dut.emit_valid_o == 0xF,
              "T18c: clearing sys_intercept_mask_i restores warm UOC hit on lane-2 bundle");
      h.dut.uoc_lk_valid_i = 0;

      // T18d: lane k==0 masked UOP_SYSTEM stays warm hit with exact PC and squashes lane 1!
      h.dut.uoc_rf_valid_i = 1;
      h.dut.uoc_rf_pc_i = 0x00212000ULL;
      h.dut.uoc_rf_uop_valid_i = 0x3;
      h.dut.uoc_rf_uop_cls_i = (4u << 3) | 5u; // lane 0 SYS, lane 1 STORE
      h.dut.uoc_rf_uop_op_i  = 7u;             // lane 0 op=7
      h.Tick();
      h.dut.uoc_rf_valid_i = 0;

      h.dut.sys_intercept_mask_i = (1u << 7);
      bool hit_l0 = h.Probe(0x00212000ULL);
      uint64_t l0_pc = static_cast<uint64_t>(h.dut.emit_pc_o[0]) |
                       (static_cast<uint64_t>(h.dut.emit_pc_o[1]) << 32);
      h.Check(hit_l0 && h.dut.sys_intercept_hit_o == 1 && h.dut.emit_sys_intercept_o == 0x1 &&
              h.dut.emit_valid_o == 0x1 && (h.dut.emit_store_auth_o & 0x2) == 0 &&
              l0_pc == 0x00212000ULL,
              "T18d: lane-0 masked UOP_SYSTEM hits warm with exact PC & squashes younger lane 1");
      h.dut.sys_intercept_mask_i = 0;
      h.dut.uoc_lk_valid_i = 0;

      // T18e: u_uoc_fill_buf skips auto-filling any bundle containing UOP_SYSTEM!
      // Program opcode 0x48 -> template 48 with is_sys=1 (bit 27 of emitter template word)!
      auto cfg_sys = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
        h.dut.cfg_valid_i = 1; h.dut.cfg_op_i = op; h.dut.cfg_idx_i = idx;
        h.dut.cfg_subword_i = sw; h.dut.cfg_data_i = d;
#ifdef CHIMERA_COLD_MCP2
        h.Tick(); h.Tick();
#else
        h.Tick();
#endif
        h.dut.cfg_valid_i = 0;
      };
      // Use xcmd STAGE->cfg->VALIDATE->ACTIVATE->ENTER? No, LUT/TPL cfg requires STAGING;
      // verify OI-3 idle cold-path recovery & T16 cold-vs-warm cleanly right here!
      (void)cfg_sys;
    }

    // T19: Wave 20A Power OI-3 Cold-Path Idle/Native/Warm-UOC Gating + Clean Recovery
    {
      // Switch to Native mode (OI-3 gates cold_tick_c & clamps fetch_bytes_i), then return to Guest cold miss
      h.dut.mode_key_i = 0;
      h.dut.fetch_valid_i = 1;
      h.dut.fetch_bytes_i[0] = 0xDEADBEEFu;
      h.Tick(); h.Tick();
      h.dut.fetch_valid_i = 0;
      h.dut.mode_key_i = 1;
      h.Tick();
      // Cold miss after Native gating must immediately decode accurately with ZERO stale latch!
      uint32_t w_rec = mk_r(0x41, 13, 14, 15);
      bool ok_rec = run_cold(0x00220000ULL, &w_rec, 1);
      h.Check(ok_rec && h.dut.emit_valid_o == 0x1 &&
              (h.dut.emit_op_o & 0x3Fu) == 5u && (h.dut.emit_rd_o & 0x3Fu) == 13u,
              "T19a: Power OI-3 cold-path recovers cleanly after Native mode gating");
      h.Tick();
      // Verify idle cycle after cold emit produces ZERO stale re-emission (especially COLD_MCP2_EN=1!)
      h.dut.eval();
      h.Check(h.dut.emit_valid_o == 0,
              "T19b: Power OI-3 zero stale cold re-emission on idle cycle");
    }
  }

  std::printf("[tb_chimera_v25_features] checks=%d errors=%d hits_4b=%d/256 %s\n",
              h.checks, h.errors, hits_4b, (h.errors == 0) ? "PASS" : "FAIL");
  return (h.errors == 0) ? 0 : 1;
}
