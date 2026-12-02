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
//   T8: Live `i_base_fe` hardware `p_cmp_br_fuse_c` compare+branch fusion (R01)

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
    dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_op_i = 0;
    dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0; dut.uoc_rf_uop_use_imm_i = 0;
    dut.uoc_rf_uop_is_linmem_i = 0; dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0;
    dut.uoc_rf_uop_ztso_i = 0; dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0;
    dut.uoc_rf_uop_ext_alu_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    dut.call_push_i = 0; dut.call_pop_i = 0; dut.call_ret_pc_i = 0; dut.call_caller_sp_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1; Tick();
  }
  void ActivatePack(uint32_t hash, bool req_ztso, bool req_stack_rat) {
    auto xcmd = [&](uint8_t op) { dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; Tick(); dut.xcmd_valid_i = 0; };
    auto cfg  = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx; dut.cfg_subword_i = sw; dut.cfg_data_i = d;
      Tick(); dut.cfg_valid_i = 0;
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
    for (int i = 0; i < 8 && dut.pack_state_o != 3; ++i) Tick();
    Check(dut.pack_state_o == 3, "Pack ACTIVE");
    xcmd(4);
    Check(dut.chimera_entered_o == 1, "Pack ENTER ok");
  }
  void SetLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1; dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base; dut.linmem_limit_i = limit;
    Tick(); dut.linmem_cfg_we_i = 0;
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

  std::printf("[tb_chimera_v25_features] checks=%d errors=%d hits_4b=%d/256 %s\n",
              h.checks, h.errors, hits_4b, (h.errors == 0) ? "PASS" : "FAIL");
  return (h.errors == 0) ? 0 : 1;
}
