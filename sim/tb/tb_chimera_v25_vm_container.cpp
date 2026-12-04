// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 22B — Live Verilator E2E Virtual-Memory Foreign-ISA Container
// Passthrough Testbench (`sim/tb/tb_chimera_v25_vm_container.cpp`)
// ============================================================================
// Strictly R01-clean generic architectural verification against LIVE Verilated
// RTL (`mosaic_chimera_vm_fetch`, `mosaic_aux6_rename`, `mosaic_chimera_parsevm`,
// `mosaic_chimera_v25_fe`, `mosaic_chimera_uop_bridge`):
//   T1: mode_key==0 0-cycle transparent native RVA23 bypass (vm_fetch + fe + bridge)
//   T2: Virtual-memory L1I + I-TLB fetch across 4 KiB & 16 KiB page boundaries
//       (15B cross-page split, PPN promotion, short-insn-before-fault, exact
//       2nd-page fault vaddr/cause=12/20, and strict PTE.X=0 enforcement)
//   T3: Live ParseVM v2 generic primitives (`PREFIX_ACC` <=4 prefixes + 5th-pfx
//       reject, `SEC_DISPATCH` escape, `BITFIELD_ASM` reg/imm assembly, `VEC_HINT`)
//       for both variable-length 1..15B CISC and fixed-32b RISC-64 encodings
//   T4: Speculative `aux6` condition-flag rename (`PHYS_AUX_N=16, BR_CKPTS=8,
//       NUM_THREADS=2`): 4-wide intra-bundle forwarding, 1-cycle branch-mispredict
//       checkpoint rollback with interleaved retirement & 0 tag leaks, SMT thread
//       isolation, full flush arch recovery, and S-mode `saux6` CSR read/write
//   T5: End-to-end variable-length CISC pack (`cisc_varlen_reg_v2`: `aux6` +
//       `Ztso` + 1..15B `guest_len` + branch mispredict rollback + 66b `LinMem` OOB)
//   T6: End-to-end fixed-32b RISC-64 pack (`risc64_fixed32_v2`: `aux6` + atomic
//       load/store-pair I05 gate + `PMLEN16` tag meta + 128b vec + `sys_intercept`
//       `cause=22` squashing younger lanes)
//   T7: Coherent SMC invalidation (`smc_inv_valid` / `coh_inv_valid`) + `FENCE.I`
//       + BPU redirect + `mode_key` switch flush & re-fetch of self-modified code
// ============================================================================

#include <verilated.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <type_traits>
#include <vector>

#include "Vmosaic_chimera_vm_fetch.h"
#include "Vmosaic_aux6_rename.h"
#include "Vmosaic_chimera_parsevm.h"
#include "Vmosaic_chimera_v25_fe.h"
#include "Vmosaic_chimera_uop_bridge.h"

namespace {

int g_checks = 0;
int g_errors = 0;

void Check(bool cond, const std::string& msg) {
  ++g_checks;
  if (!cond) {
    std::fprintf(stderr, "[FAIL] %s\n", msg.c_str());
    ++g_errors;
  }
}

template <typename T>
void SetBits(T& dst, uint32_t lsb, uint32_t width, uint64_t val) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t mask = (width == 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
    dst = static_cast<T>((static_cast<uint64_t>(dst) & ~(mask << lsb)) | ((val & mask) << lsb));
  } else {
    for (uint32_t i = 0; i < width; ++i) {
      const uint32_t bit = lsb + i;
      if ((val >> i) & 1ULL) dst[bit >> 5] |= (1u << (bit & 31u));
      else                   dst[bit >> 5] &= ~(1u << (bit & 31u));
    }
  }
}

template <typename T>
uint64_t GetBits(const T& src, uint32_t lsb, uint32_t width) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t mask = (width == 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
    return (static_cast<uint64_t>(src) >> lsb) & mask;
  } else {
    uint64_t out = 0;
    for (uint32_t i = 0; i < width; ++i) {
      const uint32_t bit = lsb + i;
      if ((src[bit >> 5] >> (bit & 31u)) & 1u) out |= (1ULL << i);
    }
    return out;
  }
}

// ParseVM v2 64-bit instruction encoder matching mosaic_chimera_parsevm.sv & pack_compiler.py
inline uint64_t EncodePvm(uint8_t op, uint8_t dst = 0, uint8_t src = 0, uint8_t cmode = 0,
                          uint8_t off = 0, uint8_t wid = 0, uint8_t aux8 = 0,
                          uint32_t imm32 = 0) {
  uint64_t w = 0;
  w |= uint64_t(op & 0xFu);
  w |= uint64_t(dst & 0x3u) << 4;
  w |= uint64_t(src & 0x3u) << 6;
  w |= uint64_t(off & 0x3Fu) << 8;
  w |= uint64_t(wid & 0x3Fu) << 14;
  w |= uint64_t(cmode & 0xFu) << 20;
  w |= uint64_t(aux8) << 24;
  w |= uint64_t(imm32) << 32;
  return w;
}

constexpr uint8_t kPvmPeek       = 0;
constexpr uint8_t kPvmConsume    = 1;
constexpr uint8_t kPvmTestMask   = 4;
constexpr uint8_t kPvmBranchFwd  = 5;
constexpr uint8_t kPvmSetField   = 6;
constexpr uint8_t kPvmSetLen     = 7;
constexpr uint8_t kPvmAccept     = 8;
constexpr uint8_t kPvmReject     = 9;
constexpr uint8_t kPvmPeekLe     = 12;
constexpr uint8_t kPvmPrefixAcc  = 13;
constexpr uint8_t kPvmSecDisp    = 14;
constexpr uint8_t kPvmBitfield   = 15;

// Pack capability bits (pack_compiler.py schema_version=2)
constexpr uint32_t kHwCapsV25Full =
    0x000FFF00u | 0xFFu | (1u << 20) | (1u << 21) | (1u << 22) | (1u << 23) | (1u << 24);

// ============================================================================
// Software Virtual-Memory L1I + I-TLB Model (4 KiB & 16 KiB Granules)
// ============================================================================
struct PageEntry {
  bool     present     = false;
  bool     pte_x       = true;
  uint64_t ppn         = 0;
  uint8_t  fault_cause = 12;
  std::vector<uint8_t> data;
};

struct VmMemoryModel {
  bool pg16k = false;
  std::map<uint64_t, PageEntry> pages;

  uint64_t PageSize() const { return pg16k ? 16384ULL : 4096ULL; }
  uint64_t PageShift() const { return pg16k ? 14u : 12u; }
  uint64_t PageMask() const { return PageSize() - 1ULL; }

  void MapPage(uint64_t va_base, uint64_t ppn, bool pte_x = true, uint8_t cause = 12) {
    PageEntry e;
    e.present     = true;
    e.pte_x       = pte_x;
    e.ppn         = ppn;
    e.fault_cause = cause;
    e.data.assign(static_cast<size_t>(PageSize()), 0u);
    pages[va_base >> PageShift()] = std::move(e);
  }

  void UnmapPage(uint64_t va_base, uint8_t cause = 12) {
    PageEntry e;
    e.present     = false;
    e.pte_x       = false;
    e.fault_cause = cause;
    pages[va_base >> PageShift()] = std::move(e);
  }

  void WriteBytes(uint64_t va, const std::vector<uint8_t>& bytes) {
    for (size_t i = 0; i < bytes.size(); ++i) {
      const uint64_t addr = va + i;
      const uint64_t vpn  = addr >> PageShift();
      const uint64_t off  = addr & PageMask();
      auto it = pages.find(vpn);
      if (it != pages.end() && it->second.present) {
        it->second.data[static_cast<size_t>(off)] = bytes[i];
      }
    }
  }

  struct BeatRsp {
    uint64_t data        = 0;
    uint64_t ppn         = 0;
    bool     page_fault  = false;
    bool     pte_x_ok    = true;
    uint8_t  fault_cause = 12;
    uint64_t fault_vaddr = 0;
  };

  BeatRsp FetchBeat64(uint64_t va) const {
    BeatRsp r;
    const uint64_t vpn  = va >> PageShift();
    const uint64_t base = (va & ~7ULL) & PageMask();
    auto it = pages.find(vpn);
    if (it == pages.end() || !it->second.present) {
      r.page_fault  = true;
      r.pte_x_ok    = false;
      r.fault_cause = (it != pages.end()) ? it->second.fault_cause : 12;
      r.fault_vaddr = va;
      return r;
    }
    const PageEntry& pe = it->second;
    r.ppn         = pe.ppn;
    r.pte_x_ok    = pe.pte_x;
    r.page_fault  = false;
    r.fault_cause = pe.fault_cause;
    r.fault_vaddr = va;
    uint64_t word = 0;
    for (int b = 0; b < 8; ++b) {
      word |= uint64_t(pe.data[static_cast<size_t>(base + b)]) << (b * 8);
    }
    r.data = word;
    return r;
  }
};

// ============================================================================
// Live RTL Wrappers
// ============================================================================
struct VmFetchDut {
  Vmosaic_chimera_vm_fetch dut;
  bool     pending_rsp = false;
  uint64_t pending_va  = 0;

  void ZeroInputs() {
    dut.clk_i = 0; dut.rst_n_i = 0;
    dut.mode_key_i = 0; dut.fetch_en_i = 1; dut.pg16k_en_i = 0;
    dut.flush_i = 0; dut.redirect_valid_i = 0; dut.redirect_pc_i = 0;
    dut.bpu_pred_taken_i = 0; dut.bpu_pred_target_i = 0;
    dut.fence_i_i = 0; dut.smc_inv_valid_i = 0; dut.smc_inv_addr_i = 0;
    dut.nat_req_valid_i = 0; dut.nat_req_va_i = 0; dut.nat_rsp_ready_i = 1;
    dut.l1i_req_ready_i = 1;
    dut.rsp_valid_i = 0; dut.rsp_data_i = 0; dut.rsp_phys_page_i = 0;
    dut.page_fault_i = 0; dut.pte_x_ok_i = 1; dut.fault_cause_i = 12; dut.fault_vaddr_i = 0;
    dut.consume_valid_i = 0; dut.consume_len_i = 0; dut.need_more_bytes_i = 0;
    pending_rsp = false; pending_va = 0;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void Reset() {
    ZeroInputs();
    for (int i = 0; i < 3; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
  }

  // Advance 1 cycle servicing 1-cycle L1I+I-TLB memory latency
  void StepWithMem(const VmMemoryModel& mem) {
    dut.pg16k_en_i = mem.pg16k ? 1 : 0;
    dut.eval();
    // Drive response from previous cycle's accepted request
    if (pending_rsp) {
      auto rsp = mem.FetchBeat64(pending_va);
      dut.rsp_valid_i     = 1;
      dut.rsp_data_i      = rsp.data;
      dut.rsp_phys_page_i = rsp.ppn;
      dut.page_fault_i    = rsp.page_fault ? 1 : 0;
      dut.pte_x_ok_i      = rsp.pte_x_ok ? 1 : 0;
      dut.fault_cause_i   = rsp.fault_cause;
      dut.fault_vaddr_i   = rsp.fault_vaddr;
    } else {
      dut.rsp_valid_i   = 0;
      dut.page_fault_i  = 0;
      dut.pte_x_ok_i    = 1;
      dut.fault_cause_i = 12;
      dut.fault_vaddr_i = 0;
    }
    dut.eval();
    bool next_pending = (dut.l1i_req_valid_o && dut.l1i_req_ready_i);
    uint64_t next_va  = dut.l1i_req_va_o;
    Tick();
    pending_rsp = next_pending;
    pending_va  = next_va;
    dut.rsp_valid_i = 0;
    dut.eval();
  }

  void Redirect(uint8_t mode_key, uint64_t pc, const VmMemoryModel& mem) {
    dut.mode_key_i       = mode_key;
    dut.redirect_valid_i = 1;
    dut.redirect_pc_i    = pc;
    dut.consume_valid_i  = 0;
    dut.need_more_bytes_i = 0;
    StepWithMem(mem);
    dut.redirect_valid_i = 0;
  }

  uint8_t WinByte(int idx) const {
    return static_cast<uint8_t>(GetBits(dut.win_bytes_o, static_cast<uint32_t>(idx * 8), 8));
  }
};

struct Aux6Dut {
  Vmosaic_aux6_rename dut;

  void ZeroInputs() {
    dut.clk_i = 0; dut.rst_n_i = 0;
    dut.alloc_valid_i = 0; dut.alloc_wr_aux6_i = 0; dut.alloc_rd_aux6_i = 0; dut.alloc_tid_i = 0;
    dut.wb_valid_i = 0; dut.wb_tag_i = 0; dut.wb_aux6_i = 0;
    dut.exec_rd0_tag_i = 0; dut.exec_rd1_tag_i = 0;
    dut.ckpt_save_i = 0; dut.ckpt_save_id_i = 0; dut.ckpt_save_tid_i = 0;
    dut.ckpt_save_at_lane_en_i = 0; dut.ckpt_save_lane_i = 0;
    dut.ckpt_restore_i = 0; dut.ckpt_restore_id_i = 0; dut.ckpt_release_mask_i = 0;
    dut.flush_i = 0; dut.flush_tid_i = 0; dut.flush_all_i = 1;
    dut.ret_valid_i = 0; dut.ret_wr_aux6_i = 0; dut.ret_tag_i = 0; dut.ret_tid_i = 0;
    dut.csr_saux6_tid_i = 0; dut.csr_saux6_we_i = 0; dut.csr_saux6_wdata_i = 0;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void Reset() {
    ZeroInputs();
    for (int i = 0; i < 3; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
  }
};

struct ParseVmDut {
  Vmosaic_chimera_parsevm dut;

  void ZeroInputs() {
    dut.clk_i = 0; dut.rst_n_i = 0; dut.cold_en_i = 1;
    dut.req_valid_i = 0; dut.abort_i = 0;
    for (int i = 0; i < 4; ++i) dut.bytes_i[i] = 0;
    dut.valid_bytes_i = 0; dut.mode_key_i = 0; dut.decode_epoch_i = 0;
    dut.cfg_clear_all_i = 0;
    dut.cfg_cam_we_i = 0; dut.cfg_cam_idx_i = 0; dut.cfg_cam_subword_i = 0; dut.cfg_cam_wdata_i = 0;
    dut.cfg_prog_we_i = 0; dut.cfg_prog_idx_i = 0; dut.cfg_prog_wdata_i = 0;
    dut.cfg_lut_ctrl_we_i = 0; dut.cfg_lut_ctrl_wdata_i = 0;
    dut.cfg_lut_we_i = 0; dut.cfg_lut_idx_i = 0; dut.cfg_lut_subword_i = 0; dut.cfg_lut_wdata_i = 0;
    dut.pvm_v2_meta_en_i = 0;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void Reset() {
    ZeroInputs();
    for (int i = 0; i < 3; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
  }

  void ClearAll() {
    dut.cfg_clear_all_i = 1;
    Tick();
    dut.cfg_clear_all_i = 0;
  }

  void WriteProg(uint8_t pc, uint64_t word) {
    dut.cfg_prog_we_i    = 1;
    dut.cfg_prog_idx_i   = pc;
    dut.cfg_prog_wdata_i = word;
    Tick();
    dut.cfg_prog_we_i = 0;
  }

  void WriteLutCtrl(uint8_t mode_key, uint8_t shift = 0, uint8_t mask = 0xFFu) {
    dut.cfg_lut_ctrl_we_i    = 1;
    dut.cfg_lut_ctrl_wdata_i = 1ULL | (uint64_t(shift & 0x3Fu) << 1) |
                               (uint64_t(mask) << 7) | (uint64_t(mode_key) << 15) |
                               (0xFFULL << 23);
    Tick();
    dut.cfg_lut_ctrl_we_i = 0;
  }

  // Program a Tier-1 LUT entry that dispatches directly to ParseVM entry PC
  void WriteLutParseVm(uint8_t idx, uint8_t pvm_entry_pc) {
    // Subword 0: [0]=valid, [5:1]=min_len (>=1), [11:6]=tpl_id, [12]=to_vm, [20:13]=vm_pc
    const uint64_t sw0 = 1ULL | (1ULL << 1) | (1ULL << 12) | (uint64_t(pvm_entry_pc) << 13);
    dut.cfg_lut_we_i      = 1;
    dut.cfg_lut_idx_i     = idx;
    dut.cfg_lut_subword_i = 0;
    dut.cfg_lut_wdata_i   = sw0;
    Tick();
    dut.cfg_lut_subword_i = 1;
    dut.cfg_lut_wdata_i   = 0;
    Tick();
    dut.cfg_lut_subword_i = 2;
    dut.cfg_lut_wdata_i   = 0;
    Tick();
    dut.cfg_lut_we_i = 0;
  }

  bool RunBytes(uint8_t mode_key, const std::vector<uint8_t>& bytes, int max_cycles = 40) {
    for (int i = 0; i < 4; ++i) dut.bytes_i[i] = 0;
    for (size_t i = 0; i < bytes.size() && i < 16; ++i) {
      SetBits(dut.bytes_i, static_cast<uint32_t>(i * 8), 8, bytes[i]);
    }
    dut.valid_bytes_i = static_cast<uint8_t>(bytes.size() > 16 ? 16 : bytes.size());
    dut.mode_key_i    = mode_key;
    dut.req_valid_i   = 1;
    Tick();
    dut.req_valid_i = 0;
    for (int c = 0; c < max_cycles; ++c) {
      if (dut.accept_o || dut.reject_o) return dut.accept_o != 0;
      Tick();
    }
    return false;
  }
};

struct FeBridgeDut {
  Vmosaic_chimera_v25_fe    fe;
  Vmosaic_chimera_uop_bridge br;

  void ZeroInputs() {
    fe.clk_i = 0; fe.rst_n_i = 0; fe.mode_key_i = 0; fe.vmid_i = 1;
    fe.hw_caps_i = kHwCapsV25Full; fe.flush_i = 0; fe.out_ready_i = 1;
    fe.native_valid_i = 0;
    for (int i = 0; i < 8; ++i) fe.native_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) fe.native_insn_i[i] = 0;
    fe.cfg_valid_i = 0; fe.cfg_op_i = 0; fe.cfg_idx_i = 0; fe.cfg_subword_i = 0; fe.cfg_data_i = 0;
    fe.xcmd_valid_i = 0; fe.xcmd_op_i = 0; fe.xcmd_arg_i = 0;
    fe.linmem_cfg_we_i = 0; fe.linmem_cfg_en_i = 0; fe.linmem_base_i = 0; fe.linmem_limit_i = 0;
    fe.fence_i_i = 0; fe.coh_inv_valid_i = 0; fe.coh_inv_addr_i = 0;
    fe.ckpt_save_i = 0; fe.ckpt_save_id_i = 0; fe.arch_commit_i = 0;
    fe.rollback_valid_i = 0; fe.rollback_to_arch_i = 0; fe.rollback_ckpt_id_i = 0;
    fe.fetch_valid_i = 0; fe.fetch_pc_i = 0; fe.fetch_valid_bytes_i = 0;
    for (int i = 0; i < 4; ++i) fe.fetch_bytes_i[i] = 0;
    fe.fetch_asid_i = 7; fe.fetch_phys_page_i = 0x100; fe.fetch_code_gen_i = 1;
    fe.fetch_exec_perm_ok_i = 1; fe.fetch_bundle_flush_i = 0; fe.fetch_linmem_addr_i = 0;
    fe.cstack_cmd_valid_i = 0; fe.cstack_cmd_op_i = 0; fe.cstack_cmd_depth_i = 0;
    fe.cstack_cmd_cond_i = 0; fe.cstack_cmd_taken_i = 0; fe.cstack_cmd_arity_i = 0;
    fe.cstack_cmd_cont_pc_i = 0; fe.cstack_cmd_end_pc_i = 0;
    fe.uoc_en_i = 1; fe.uoc_lk_valid_i = 0; fe.uoc_lk_pc_i = 0; fe.uoc_lk_sp_i = 0;
    fe.uoc_rf_valid_i = 0; fe.uoc_rf_pc_i = 0; fe.uoc_rf_sp_entry_i = 0; fe.uoc_rf_sp_exit_i = 0;
    fe.uoc_rf_guest_bytes_i = 0; fe.uoc_rf_guest_ops_i = 0; fe.uoc_rf_tail_kind_i = 0;
    fe.uoc_rf_branch_tgt_pc_i = 0; fe.uoc_rf_uop_valid_i = 0;
    fe.uoc_rf_uop_cls_i = 0; fe.uoc_rf_uop_dom_i = 0; fe.uoc_rf_uop_rd_i = 0;
    fe.uoc_rf_uop_rs1_i = 0; fe.uoc_rf_uop_rs2_i = 0; fe.uoc_rf_uop_rs3_i = 0;
    fe.uoc_rf_uop_op_i = 0; fe.uoc_rf_uop_msz_i = 0; fe.uoc_rf_uop_aux_i = 0;
    fe.uoc_rf_uop_use_imm_i = 0; fe.uoc_rf_uop_is_amo_i = 0;
    fe.uoc_rf_uop_amo_aq_i = 0; fe.uoc_rf_uop_amo_rl_i = 0;
    fe.uoc_rf_uop_is_linmem_i = 0; fe.uoc_rf_uop_flag0_i = 0; fe.uoc_rf_uop_flag1_i = 0;
    fe.uoc_rf_uop_ztso_i = 0; fe.uoc_rf_uop_wr_aux6_i = 0; fe.uoc_rf_uop_rd_aux6_i = 0;
    fe.uoc_rf_uop_ext_alu_i = 0; fe.uoc_rf_uop_store_auth_i = 0;
    fe.uoc_rf_uop_macro_cont_prev_i = 0; fe.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) fe.uoc_rf_uop_imm_i[i] = 0;
    fe.uoc_canon_rat_en_i = 0; fe.uoc_lk_canon_rat_ok_i = 1; fe.uoc_rf_canon_rat_i = 1;
    fe.uoc_rf_trace_has_br0_i = 0; fe.uoc_rf_trace_br0_slot_i = 0;
    fe.uoc_rf_trace_br0_pred_taken_i = 0; fe.uoc_rf_trace_br0_alt_pc_i = 0;
    fe.uoc_rf_trace_br0_alt_sp_i = 0; fe.uoc_auto_rf_en_i = 0; fe.addr_mem_fuse_en_i = 0;
    fe.native_uoc_en_i = 0; fe.sys_intercept_mask_i = 0;
    fe.uoc_way_lock_mask_i = 0; fe.nat_af_valid_i = 0; fe.nat_af_pc_i = 0;
    fe.nat_af_bytes_i = 16; fe.nat_af_ops_i = 4; fe.nat_af_uop_valid_i = 0;
    fe.nat_af_uop_cls_i = 0; fe.nat_af_uop_rd_i = 0; fe.nat_af_uop_rs1_i = 0;
    fe.nat_af_uop_rs2_i = 0; fe.nat_af_uop_op_i = 0; fe.nat_af_uop_msz_i = 0;
    fe.nat_af_uop_aux_i = 0; fe.nat_af_uop_use_imm_i = 0;
    for (int i = 0; i < 8; ++i) fe.nat_af_uop_imm_i[i] = 0;
    fe.uoc_rf_uop_guest_len_i = 0; fe.guest_meta_pack_en_i = 0;
    fe.call_push_i = 0; fe.call_pop_i = 0; fe.call_ret_pc_i = 0; fe.call_caller_sp_i = 0;

    // Bridge defaults
    br.chimera_active_i = 0; br.emit_valid_i = 0; br.emit_class_i = 0; br.emit_domain_i = 0;
    br.emit_rd_i = 0; br.emit_rs1_i = 0; br.emit_rs2_i = 0; br.emit_rs3_i = 0;
    for (int i = 0; i < 8; ++i) { br.emit_imm_i[i] = 0; br.emit_pc_i[i] = 0; }
    br.emit_op_i = 0; br.emit_mem_size_i = 0; br.emit_aux_ctrl_i = 0;
    br.emit_use_imm_i = 0; br.emit_is_amo_i = 0; br.emit_amo_aq_i = 0; br.emit_amo_rl_i = 0;
    br.emit_is_ext_alu_i = 0; br.emit_op_flag0_i = 0; br.emit_op_flag1_i = 0;
    br.trap_valid_i = 0; br.oob_trap_i = 0; br.trap_pc_i = 0;
    br.sys_intercept_mask_i = 0; br.emit_sys_intercept_i = 0;
    br.cfi_trap_en_i = 0; br.cfi_trap_valid_i = 0; br.cfi_trap_kind_i = 0; br.emit_cfi_fail_i = 0;
    br.ptr_mask_en_i = 0; br.ptr_pmm_i = 0; br.emit_tag_meta_i = 0;
    br.emit_guest_len_i = 0; br.emit_macro_first_i = 0xFu; br.emit_macro_last_i = 0xFu;
    br.emit_wr_aux6_i = 0; br.emit_rd_aux6_i = 0; br.guest_meta_pack_en_i = 0;
    br.clk_i = 0; br.rst_n_i = 1; br.flush_i = 0; br.inj_ready_i = 1;
  }

  void ConnectFeToBridge(uint32_t sys_mask = 0, bool ptr_en = false, uint8_t pmm = 0,
                         uint32_t tag_meta = 0, bool pack_meta = false) {
    fe.eval();
    br.chimera_active_i     = (fe.mode_key_i != 0) ? 1 : 0;
    br.emit_valid_i         = fe.emit_valid_o;
    br.emit_class_i         = fe.emit_class_o;
    br.emit_domain_i        = fe.emit_domain_o;
    br.emit_rd_i            = fe.emit_rd_o;
    br.emit_rs1_i           = fe.emit_rs1_o;
    br.emit_rs2_i           = fe.emit_rs2_o;
    br.emit_rs3_i           = fe.emit_rs3_o;
    for (int i = 0; i < 8; ++i) {
      br.emit_imm_i[i] = fe.emit_imm_o[i];
      br.emit_pc_i[i]  = fe.emit_pc_o[i];
    }
    br.emit_op_i            = fe.emit_op_o;
    br.emit_mem_size_i      = fe.emit_mem_size_o;
    br.emit_aux_ctrl_i      = fe.emit_aux_ctrl_o;
    br.emit_use_imm_i       = fe.emit_use_imm_o;
    br.emit_is_amo_i        = fe.emit_is_amo_o;
    br.emit_amo_aq_i        = fe.emit_amo_aq_o;
    br.emit_amo_rl_i        = fe.emit_amo_rl_o;
    br.emit_is_ext_alu_i    = fe.emit_is_ext_alu_o;
    br.emit_op_flag0_i      = fe.emit_op_flag0_o;
    br.emit_op_flag1_i      = fe.emit_op_flag1_o;
    br.trap_valid_i         = fe.trap_valid_o;
    br.oob_trap_i           = fe.oob_trap_o;
    br.trap_pc_i            = fe.trap_pc_o;
    br.sys_intercept_mask_i = sys_mask;
    br.emit_sys_intercept_i = fe.emit_sys_intercept_o;
    br.ptr_mask_en_i        = ptr_en ? 1 : 0;
    br.ptr_pmm_i            = pmm;
    br.emit_tag_meta_i      = tag_meta;
    br.emit_guest_len_i     = fe.emit_guest_len_o;
    br.emit_macro_first_i   = fe.emit_macro_first_o;
    br.emit_macro_last_i    = fe.emit_macro_last_o;
    br.emit_wr_aux6_i       = fe.emit_wr_aux6_o;
    br.emit_rd_aux6_i       = fe.emit_rd_aux6_o;
    br.guest_meta_pack_en_i = pack_meta ? 1 : 0;
    br.eval();
  }

  void Tick() {
    fe.clk_i = 0; br.clk_i = 0; fe.eval(); br.eval();
    fe.clk_i = 1; br.clk_i = 1; fe.eval(); br.eval();
    fe.clk_i = 0; br.clk_i = 0; fe.eval(); br.eval();
  }

  void Reset() {
    ZeroInputs();
    for (int i = 0; i < 4; ++i) Tick();
    fe.rst_n_i = 1; br.rst_n_i = 1;
    Tick();
  }

  void ActivatePack(uint8_t mode_key, uint32_t hash, uint32_t caps_req, bool req_ztso) {
    auto xcmd = [&](uint8_t op) {
      fe.xcmd_valid_i = 1; fe.xcmd_op_i = op; Tick(); fe.xcmd_valid_i = 0;
    };
    auto cfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
      fe.cfg_valid_i = 1; fe.cfg_op_i = op; fe.cfg_idx_i = idx;
      fe.cfg_subword_i = sw; fe.cfg_data_i = data;
      Tick(); fe.cfg_valid_i = 0;
    };
    fe.mode_key_i = mode_key;
    xcmd(1); // STAGE
    cfg(3, 0, 0, (uint64_t(hash) << 32) | hash);
    cfg(3, 0, 1, (uint64_t(caps_req) << 32) | 0x43484D34ULL);
    cfg(3, 0, 2, (32ULL << 48) | (64ULL << 32) | (64ULL << 16) | 32ULL);
    cfg(3, 0, 3, (req_ztso ? 1ULL : 0ULL) | 4ULL | 8ULL); // linmem_guard=1, v2_emit=1
    xcmd(2); Check(fe.xcmd_ok_o == 1, "Pack VALIDATE ok");
    xcmd(3); // ACTIVATE
    for (int i = 0; i < 16 && fe.pack_state_o != 3; ++i) Tick();
    Check(fe.pack_state_o == 3, "Pack ACTIVE");
    xcmd(4); // ENTER
    Check(fe.chimera_entered_o == 1, "Pack ENTER ok");
  }
};

// ============================================================================
// T1: mode_key == 0 -> 0-Cycle Transparent Native RVA23 Bypass
// ============================================================================
void RunT1NativeBypass() {
  VmFetchDut vmf;
  FeBridgeDut fb;
  vmf.Reset();
  fb.Reset();

  vmf.dut.mode_key_i      = 0;
  vmf.dut.nat_req_valid_i = 1;
  vmf.dut.nat_req_va_i    = 0x0000000080001004ULL;
  vmf.dut.l1i_req_ready_i = 1;
  vmf.dut.rsp_valid_i     = 1;
  vmf.dut.rsp_data_i      = 0x002081B300100093ULL;
  vmf.dut.pte_x_ok_i      = 1;
  vmf.dut.page_fault_i    = 0;
  vmf.dut.eval();

  Check(vmf.dut.native_bypass_o == 1, "T1: vm_fetch native_bypass_o==1 on mode_key==0");
  Check(vmf.dut.l1i_req_valid_o == 1, "T1: vm_fetch 0-cycle req pass-through");
  Check(vmf.dut.l1i_req_va_o == 0x0000000080001004ULL, "T1: vm_fetch 0-cycle VA pass-through");
  Check(vmf.dut.nat_req_ready_o == 1, "T1: vm_fetch 0-cycle req_ready pass-through");
  Check(vmf.dut.nat_rsp_valid_o == 1, "T1: vm_fetch 0-cycle rsp_valid pass-through");
  Check(vmf.dut.nat_rsp_data_o == 0x002081B300100093ULL, "T1: vm_fetch 0-cycle rsp_data pass-through");
  Check(vmf.dut.nat_rsp_fault_o == 0, "T1: vm_fetch no fault when PTE.X==1");
  Check(vmf.dut.win_valid_o == 0 && vmf.dut.win_valid_bytes_o == 0, "T1: Chimera window idle in native mode");

  // PTE.X=0 must raise fault even in native bypass
  vmf.dut.pte_x_ok_i    = 0;
  vmf.dut.fault_cause_i = 12;
  vmf.dut.eval();
  Check(vmf.dut.nat_rsp_fault_o == 1 && vmf.dut.nat_rsp_fault_cause_o == 12,
        "T1: native bypass enforces PTE.X=0 fault");

  // FE & Bridge 0-cycle native bypass
  fb.fe.mode_key_i     = 0;
  fb.fe.native_valid_i = 0x3u;
  SetBits(fb.fe.native_pc_i, 0, 64, 0x80001000ULL);
  SetBits(fb.fe.native_pc_i, 64, 64, 0x80001004ULL);
  SetBits(fb.fe.native_insn_i, 0, 32, 0x00100093u);
  SetBits(fb.fe.native_insn_i, 32, 32, 0x002081B3u);
  fb.ConnectFeToBridge();
  Check(fb.fe.native_bypass_o == 1, "T1: v25_fe native_bypass_o==1");
  Check(fb.fe.native_out_valid_o == 0x3u, "T1: v25_fe native insns pass through in 0 cycles");
  Check(fb.br.inj_en_o == 0 && fb.br.inj_valid_o == 0 && fb.br.inj_count_o == 0,
        "T1: uop_bridge completely idle on mode_key==0");
  std::printf("[PASS] T1: mode_key==0 0-cycle transparent native RVA23 bypass\n");
}

// ============================================================================
// T2: Virtual-Memory L1I + I-TLB 4 KiB & 16 KiB Cross-Page 15B Fetch + Faults
// ============================================================================
void RunT2VmFetchCrossPage() {
  VmFetchDut vmf;
  vmf.Reset();

  // --- T2a: 4 KiB clean 15B cross-page split + PPN promotion ---
  VmMemoryModel mem4k;
  mem4k.pg16k = false;
  mem4k.MapPage(0x10000ULL, 0x101ULL, true);
  mem4k.MapPage(0x11000ULL, 0x205ULL, true);
  std::vector<uint8_t> insn15 = {
      0x66, 0x67, 0xF0, 0x49, 0x0F, 0x58, 0x84,  // 7 bytes at 0x10FF9..0x10FFF (page 0)
      0x20, 0x11, 0x22, 0x33, 0x44, 0xAA, 0xBB, 0xCC, 0x90 // 8 bytes at 0x11000..0x11007 (page 1)
  };
  mem4k.WriteBytes(0x10FF9ULL, insn15);

  vmf.Redirect(0x11, 0x10FF9ULL, mem4k);
  for (int i = 0; i < 5; ++i) vmf.StepWithMem(mem4k);

  Check(vmf.dut.win_valid_o == 1, "T2a: 4KiB cross-page window valid");
  Check(vmf.dut.win_valid_bytes_o == 16, "T2a: 4KiB cross-page filled 16B window");
  Check(vmf.dut.win_pc_o == 0x10FF9ULL, "T2a: 4KiB exact unaligned win_pc");
  Check(vmf.dut.win_cross_page_o == 1, "T2a: 4KiB win_cross_page_o==1");
  Check(vmf.dut.win_phys_page_o == 0x101ULL, "T2a: 4KiB page 0 PPN==0x101");
  Check(vmf.dut.win_phys_page_hi_valid_o == 1 && vmf.dut.win_phys_page_hi_o == 0x205ULL,
        "T2a: 4KiB page 1 hi PPN==0x205");
  Check(vmf.dut.win_exec_perm_ok_o == 1 && vmf.dut.win_fault_o == 0, "T2a: 4KiB exec_perm ok, no fault");
  for (int b = 0; b < 15; ++b) {
    Check(vmf.WinByte(b) == insn15[static_cast<size_t>(b)],
          "T2a: 15B cross-4KiB byte[" + std::to_string(b) + "] exact");
  }

  // Consume all 15 bytes -> PC crosses into 0x11008 and PPN promotes to 0x205!
  vmf.dut.consume_valid_i = 1;
  vmf.dut.consume_len_i   = 15;
  vmf.StepWithMem(mem4k);
  vmf.dut.consume_valid_i = 0;
  Check(vmf.dut.win_pc_o == 0x11008ULL, "T2a: 15B consume advanced win_pc to 0x11008");
  Check(vmf.dut.win_phys_page_o == 0x205ULL, "T2a: crossing page promoted PPN to 0x205");

  // --- T2b: 4 KiB cross-page split + 2nd-page fault (cause=12) ---
  mem4k.MapPage(0x20000ULL, 0x301ULL, true);
  mem4k.UnmapPage(0x21000ULL, 12);
  mem4k.WriteBytes(0x20FFAULL, {0x01, 0x02, 0x03, 0x04, 0x05, 0x06});

  vmf.Redirect(0x11, 0x20FFAULL, mem4k);
  for (int i = 0; i < 4; ++i) vmf.StepWithMem(mem4k);

  Check(vmf.dut.win_valid_o == 1 && vmf.dut.win_valid_bytes_o == 6,
        "T2b: 6B valid bytes from page 0 before faulting page 1");
  Check(vmf.dut.win_tail_fault_o == 1, "T2b: win_tail_fault_o==1 recorded for page 1");
  // Short 4B instruction stays in page 0 -> need_more_bytes=0 -> NO false trap!
  vmf.dut.need_more_bytes_i = 0;
  vmf.dut.eval();
  Check(vmf.dut.win_fault_o == 0 && vmf.dut.win_exec_perm_ok_o == 1,
        "T2b: short insn before fault does NOT false-trap");
  // 15B straddling instruction needs bytes past page 0 -> exact 2nd-page fault VA!
  vmf.dut.need_more_bytes_i = 1;
  vmf.dut.eval();
  Check(vmf.dut.win_fault_o == 1 && vmf.dut.win_exec_perm_ok_o == 0,
        "T2b: straddling 15B insn raises win_fault_o==1");
  Check(vmf.dut.win_fault_cause_o == 12, "T2b: 2nd-page fault cause==12");
  Check(vmf.dut.win_fault_vaddr_o == 0x21000ULL,
        "T2b: exact 2nd-page fault vaddr==0x21000 (NOT 0x20FFA!)");

  // --- T2c: 16 KiB page (pg16k_en=1) clean 15B cross-page + PTE.X=0 rejection (cause=20) ---
  VmMemoryModel mem16k;
  mem16k.pg16k = true;
  mem16k.MapPage(0x40000ULL, 0x401ULL, true);
  mem16k.MapPage(0x44000ULL, 0x409ULL, true);
  mem16k.MapPage(0x50000ULL, 0x501ULL, true);
  mem16k.MapPage(0x54000ULL, 0x509ULL, false, 20); // PTE.X = 0, guest page fault cause=20!

  // Mid-16KiB boundary at 0x41000 is NOT a page boundary when pg16k=1!
  mem16k.WriteBytes(0x40FF9ULL, insn15);
  vmf.Redirect(0x22, 0x40FF9ULL, mem16k);
  for (int i = 0; i < 5; ++i) vmf.StepWithMem(mem16k);
  Check(vmf.dut.win_valid_bytes_o == 16 && vmf.dut.win_cross_page_o == 0,
        "T2c: 0x40FF9..0x41008 does NOT cross 16KiB page boundary");

  // True 16 KiB boundary at 0x43FF5..0x44004
  mem16k.WriteBytes(0x43FF5ULL, insn15);
  vmf.Redirect(0x22, 0x43FF5ULL, mem16k);
  for (int i = 0; i < 5; ++i) vmf.StepWithMem(mem16k);
  Check(vmf.dut.win_valid_bytes_o == 16 && vmf.dut.win_cross_page_o == 1,
        "T2c: 0x43FF5..0x44004 crosses 16KiB boundary cleanly");
  Check(vmf.dut.win_phys_page_o == 0x401ULL && vmf.dut.win_phys_page_hi_o == 0x409ULL,
        "T2c: 16KiB cross-page dual PPNs exact");
  for (int b = 0; b < 15; ++b) {
    Check(vmf.WinByte(b) == insn15[static_cast<size_t>(b)],
          "T2c: 15B cross-16KiB byte[" + std::to_string(b) + "] exact");
  }

  // 16 KiB 2nd-page PTE.X=0 rejection (cause=20)
  mem16k.WriteBytes(0x53FF8ULL, {0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7});
  mem16k.WriteBytes(0x54000ULL, {0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE});
  vmf.Redirect(0x22, 0x53FF8ULL, mem16k);
  for (int i = 0; i < 4; ++i) vmf.StepWithMem(mem16k);
  vmf.dut.need_more_bytes_i = 1;
  vmf.dut.eval();
  Check(vmf.dut.q_count_o == 8, "T2c: PTE.X=0 beat NEVER installed into byte queue");
  Check(vmf.dut.win_fault_o == 1 && vmf.dut.win_fault_cause_o == 20 &&
        vmf.dut.win_fault_vaddr_o == 0x54000ULL,
        "T2c: 16KiB 2nd-page PTE.X=0 exact fault cause=20 vaddr=0x54000");

  std::printf("[PASS] T2: 4KiB & 16KiB cross-page 15B fetch + exact 2nd-page fault + PTE.X\n");
}

// ============================================================================
// T3: Live ParseVM v2 Generic Primitives (CISC 1..15B + RISC-64 Fixed-32b)
// ============================================================================
void RunT3ParseVmV2() {
  ParseVmDut pvm;
  pvm.Reset();
  pvm.ClearAll();

  // --- T3a: Variable-length CISC 15B multi-prefix + 0x0F escape + bitfield + VEC_HINT ---
  // Tier-3 ParseVM fallback enters at PC=0, ptr=0 to scan up to 4 prefix bytes!
  pvm.WriteLutCtrl(0x11, 0, 0xFF);

  // Program at PC 0..15:
  //   0: PREFIX_ACC match 0x66 -> flag bit 0 (OPSIZE)
  //   1: PREFIX_ACC match 0x67 -> flag bit 1 (ADDRSIZE)
  //   2: PREFIX_ACC match 0xF0 -> flag bit 4 (LOCK)
  //   3: PREFIX_ACC match 0x40/0xF0 -> flag bit 2 (EXT_REG) + cmode[0]=1 captures low nibble
  //   4: PREFIX_ACC match 0x66 with cmode[1]=1 (overflow reject if >4 prefixes!)
  //   5: SEC_DISPATCH match 0x0F -> sets PFX_ESC_SEC (bit 5), reads next opcode to acc[0], branches +2 (PC=7)
  //   6: REJECT (fallback if no escape)
  //   7: BITFIELD_ASM from window+ptr: rmdesc reg[5:3] -> acc[0] & field[0] (off=3, wid=3, cmode=9: win+to_fld)
  //   8: BITFIELD_ASM from window+ptr: rmdesc rm[2:0]  -> acc[1] & field[1] (off=0, wid=3, cmode=9)
  //   9: CONSUME 1 byte (reg-mem descriptor byte)
  //  10: PEEK_LE 4 bytes disp32 -> acc[2] & field[2] (wid=4, cmode=8: auto-consume + to_fld)
  //  11: CONSUME 4 bytes imm32 (exact 15B: 4 prefixes + 2B esc/op + 1B rmdesc + 4B disp + 4B imm)
  pvm.WriteProg(0,  EncodePvm(kPvmPrefixAcc, 0, 0, 0x0, 0, 0, 0, (0x0001u << 16) | (0x66u << 8) | 0xFFu));
  pvm.WriteProg(1,  EncodePvm(kPvmPrefixAcc, 0, 0, 0x0, 0, 0, 0, (0x0002u << 16) | (0x67u << 8) | 0xFFu));
  pvm.WriteProg(2,  EncodePvm(kPvmPrefixAcc, 0, 0, 0x0, 0, 0, 0, (0x0010u << 16) | (0xF0u << 8) | 0xFFu));
  pvm.WriteProg(3,  EncodePvm(kPvmPrefixAcc, 0, 0, 0x1, 0, 0, 0, (0x0004u << 16) | (0x40u << 8) | 0xF0u));
  pvm.WriteProg(4,  EncodePvm(kPvmPrefixAcc, 0, 0, 0x2, 0, 0, 0, (0x0008u << 16) | (0xF3u << 8) | 0xFFu));
  // cmode=2: consume both escape byte (0x0F) and secondary opcode byte (0x58); aux8=2 -> PC=7
  pvm.WriteProg(5,  EncodePvm(kPvmSecDisp,   0, 0, 0x2, 0, 0, 2, (0x0Fu << 8) | 0xFFu));
  pvm.WriteProg(6,  EncodePvm(kPvmReject));
  pvm.WriteProg(7,  EncodePvm(kPvmBitfield,  0, 0, 0x9, 3, 3, 0, 0)); // rmdesc.reg -> field0
  pvm.WriteProg(8,  EncodePvm(kPvmBitfield,  1, 0, 0x9, 0, 3, 0, 0)); // rmdesc.rm  -> field1
  pvm.WriteProg(9,  EncodePvm(kPvmConsume,   0, 0, 0x0, 0, 0, 1, 0)); // consume rmdesc (ptr=7)
  pvm.WriteProg(10, EncodePvm(kPvmPeekLe,    2, 0, 0x8, 0, 4, 0, 0)); // disp32 -> field2, ptr=11
  pvm.WriteProg(11, EncodePvm(kPvmConsume,   0, 0, 0x0, 0, 0, 4, 0)); // consume imm32 (ptr=15)
  pvm.WriteProg(12, EncodePvm(kPvmPrefixAcc, 3, 0, 0xC, 0, 0, 0x24, 0)); // VEC_HINT=0x24
  pvm.WriteProg(13, EncodePvm(kPvmSetLen,    0, 0, 0x1, 0, 0, 0, 0)); // len = ptr (15)
  pvm.WriteProg(14, EncodePvm(kPvmAccept,    0, 0, 0x0, 0, 0, 21, 0)); // template 21

  // 15-byte guest instruction: 66 67 F0 49 | 0F 58 | D5 (reg=2, rm=5) | 78 56 34 12 | DE AD BE EF
  std::vector<uint8_t> cisc15 = {
      0x66, 0x67, 0xF0, 0x49, 0x0F, 0x58, 0xD5,
      0x78, 0x56, 0x34, 0x12, 0xDE, 0xAD, 0xBE, 0xEF
  };
  bool acc = pvm.RunBytes(0x11, cisc15);
  Check(acc, "T3a: ParseVM v2 accepted 15B multi-prefix + 0x0F escape CISC instruction");
  Check(pvm.dut.insn_len_o == 15 && pvm.dut.guest_len_o == 15, "T3a: exact guest_len_o==15");
  Check(pvm.dut.template_id_o == 21, "T3a: template_id==21");
  Check(pvm.dut.pfx_cnt_o == 4, "T3a: pfx_cnt_o==4");
  Check((pvm.dut.pfx_flags_o & 0x0F77u) == 0x0977u,
        "T3a: pfx_flags_o captured OPSIZE|ADDRSIZE|EXT_REG|LOCK|ESC_SEC|VEC128 + low nibble 0x9");
  Check(pvm.dut.sec_table_o == 1, "T3a: sec_table_o==1 on 0x0F dispatch");
  Check(pvm.dut.vec_lane_hint_o == 0x24, "T3a: vec_lane_hint_o==0x24");
  Check(pvm.dut.field0_o == 2 && pvm.dut.field1_o == 5 && pvm.dut.field2_o == 0x12345678ULL,
        "T3a: BITFIELD_ASM & PEEK_LE extracted reg=2, rm=5, disp32=0x12345678");

  // Negative test: 5th prefix byte (0xF3 after 4 prefixes) must REJECT!
  std::vector<uint8_t> cisc_bad5 = {
      0x66, 0x67, 0xF0, 0x49, 0xF3, 0x0F, 0x58, 0xD5, 0, 0, 0, 0, 0, 0, 0
  };
  bool acc5 = pvm.RunBytes(0x11, cisc_bad5);
  Check(!acc5 && pvm.dut.reject_o == 1, "T3a: 5th prefix cleanly rejected by PVM_PREFIX_ACC cap");

  // --- T3b: Fixed-32b RISC-64 32-reg BITFIELD_ASM extraction (Tier-1 LUT -> ParseVM PC=20) ---
  pvm.WriteLutCtrl(0x22, 24, 0xFF); // top byte [31:24] as primary opcode
  pvm.WriteLutParseVm(0x91, 20);    // opcode 0x91 -> PC 20
  // PEEK_LE abs off=0, wid=4 bytes (cmode=0x5: abs + no-advance) -> acc[3] holds full 32b insn
  pvm.WriteProg(20, EncodePvm(kPvmPeekLe,   3, 0, 0x5, 0,  4, 0, 0));
  pvm.WriteProg(21, EncodePvm(kPvmBitfield, 0, 3, 0x8, 0,  5, 0, 0)); // acc[3][4:0]   -> field0 (rd)
  pvm.WriteProg(22, EncodePvm(kPvmBitfield, 1, 3, 0x8, 5,  5, 0, 0)); // acc[3][9:5]   -> field1 (rs1)
  pvm.WriteProg(23, EncodePvm(kPvmBitfield, 2, 3, 0x8, 10, 5, 0, 0)); // acc[3][14:10] -> field2 (rs2)
  pvm.WriteProg(24, EncodePvm(kPvmBitfield, 3, 3, 0xA, 15, 9, 0, 0)); // acc[3][23:15] sext -> field3 (simm9)
  pvm.WriteProg(25, EncodePvm(kPvmSetLen,   0, 0, 0x0, 0,  0, 4, 0)); // fixed 4B
  pvm.WriteProg(26, EncodePvm(kPvmAccept,   0, 0, 0x0, 0,  0, 12, 0));

  // Build 32-bit word: op=0x91, simm9=-17 (0x1EF), rs2=21, rs1=14, rd=29
  const uint32_t risc_w = (0x91u << 24) | ((0x1EFu & 0x1FFu) << 15) |
                          (21u << 10) | (14u << 5) | 29u;
  std::vector<uint8_t> risc4 = {
      uint8_t(risc_w & 0xFF), uint8_t((risc_w >> 8) & 0xFF),
      uint8_t((risc_w >> 16) & 0xFF), uint8_t((risc_w >> 24) & 0xFF)
  };
  bool acc_r = pvm.RunBytes(0x22, risc4);
  Check(acc_r && pvm.dut.guest_len_o == 4 && pvm.dut.template_id_o == 12,
        "T3b: RISC-64 fixed-32b ParseVM accepted len=4, tpl=12");
  Check(pvm.dut.field0_o == 29 && pvm.dut.field1_o == 14 && pvm.dut.field2_o == 21 &&
        pvm.dut.field3_o == static_cast<uint64_t>(-17LL),
        "T3b: RISC-64 BITFIELD_ASM extracted rd=29, rs1=14, rs2=21, simm9=-17");

  std::printf("[PASS] T3: Live ParseVM v2 generic primitives (CISC 15B + RISC-64 fixed-32b)\n");
}

// ============================================================================
// T4: Speculative `aux6` Rename + 1-Cycle Mispredict Rollback + SMT + CSR
// ============================================================================
void RunT4Aux6Rename() {
  Aux6Dut aux;
  aux.Reset();

  // Initial state: NUM_THREADS=2 -> tags 0 & 1 architectural, 14 free tags
  Check(aux.dut.free_count_o == 14, "T4: initial free_count==14 (16 phys - 2 SMT threads)");

  // T4a: 4-wide intra-bundle rename forwarding on Thread 0 + checkpoint at lane 1!
  //   lane0: wr_aux6=1 -> allocates T_a
  //   lane1: rd_aux6=1 -> reads T_a; save ckpt 0 at lane 1 (so ckpt 0 tag == T_a, ytags == {T_b})
  //   lane2: wr_aux6=1 -> allocates T_b (younger than ckpt 0!)
  //   lane3: rd_aux6=1 -> reads T_b
  aux.dut.alloc_tid_i            = 0;
  aux.dut.alloc_valid_i          = 0xFu;
  aux.dut.alloc_wr_aux6_i        = 0x5u; // lanes 0, 2
  aux.dut.alloc_rd_aux6_i        = 0xAu; // lanes 1, 3
  aux.dut.ckpt_save_i            = 1;
  aux.dut.ckpt_save_id_i         = 0;
  aux.dut.ckpt_save_tid_i        = 0;
  aux.dut.ckpt_save_at_lane_en_i = 1;
  aux.dut.ckpt_save_lane_i       = 1;
  aux.dut.eval();

  const uint8_t tag_a = static_cast<uint8_t>(GetBits(aux.dut.alloc_wr_tag_o, 0, 4));
  const uint8_t tag_b = static_cast<uint8_t>(GetBits(aux.dut.alloc_wr_tag_o, 8, 4));
  const uint8_t rd1   = static_cast<uint8_t>(GetBits(aux.dut.alloc_rd_tag_o, 4, 4));
  const uint8_t rd3   = static_cast<uint8_t>(GetBits(aux.dut.alloc_rd_tag_o, 12, 4));
  Check(aux.dut.alloc_ready_o == 1, "T4a: 4-wide alloc_ready==1");
  Check(tag_a != tag_b && rd1 == tag_a && rd3 == tag_b,
        "T4a: 4-wide intra-bundle producer->consumer forwarding exact");
  aux.Tick();
  aux.dut.alloc_valid_i = 0; aux.dut.ckpt_save_i = 0;
  Check(aux.dut.free_count_o == 12, "T4a: free_count==12 after 2 allocs");

  // Allocate 2 more speculative tags on Thread 0 (younger than ckpt 0)
  aux.dut.alloc_tid_i     = 0;
  aux.dut.alloc_valid_i   = 0x3u;
  aux.dut.alloc_wr_aux6_i = 0x3u;
  aux.dut.alloc_rd_aux6_i = 0;
  aux.Tick();
  aux.dut.alloc_valid_i = 0;
  Check(aux.dut.free_count_o == 10, "T4b: free_count==10 after 2 more spec allocs on T0");

  // Allocate 1 speculative tag on SMT Thread 1 -> MUST survive T0's branch mispredict!
  aux.dut.alloc_tid_i     = 1;
  aux.dut.alloc_valid_i   = 0x1u;
  aux.dut.alloc_wr_aux6_i = 0x1u;
  aux.dut.eval();
  const uint8_t t1_tag = static_cast<uint8_t>(GetBits(aux.dut.alloc_wr_tag_o, 0, 4));
  aux.Tick();
  aux.dut.alloc_valid_i = 0;
  Check(aux.dut.free_count_o == 9, "T4b: free_count==9 after T1 alloc");

  // Complete WB on tag_a (value=0x2B) & retire tag_a on Thread 0 BEFORE branch mispredict!
  aux.dut.wb_valid_i = 1; aux.dut.wb_tag_i = tag_a; aux.dut.wb_aux6_i = 0x2B;
  aux.dut.exec_rd0_tag_i = tag_a;
  aux.dut.eval();
  Check(aux.dut.exec_rd0_ready_o == 1 && aux.dut.exec_rd0_val_o == 0x2B,
        "T4b: same-cycle WB bypass on exec_rd0 exact");
  aux.dut.ret_valid_i = 0x1u; aux.dut.ret_wr_aux6_i = 0x1u;
  aux.dut.ret_tag_i   = tag_a; aux.dut.ret_tid_i = 0;
  aux.Tick();
  aux.dut.wb_valid_i = 0; aux.dut.ret_valid_i = 0;
  Check(GetBits(aux.dut.arch_aux6_o, 0, 6) == 0x2B, "T4b: retired tag_a updated arch_aux6[0]=0x2B");
  Check(aux.dut.free_count_o == 10, "T4b: retiring tag_a freed old arch tag 0 -> free_count==10");

  // 1-Cycle Branch Mispredict Rollback on ckpt 0 -> reclaims tag_b + 2 younger tags (3 tags!)
  aux.dut.ckpt_restore_i    = 1;
  aux.dut.ckpt_restore_id_i = 0;
  aux.Tick();
  aux.dut.ckpt_restore_i = 0;
  Check(GetBits(aux.dut.spec_tag_o, 0, 4) == tag_a, "T4b: 1-cycle rollback restored T0 spec_tag to tag_a");
  Check(aux.dut.free_count_o == 13, "T4b: 1-cycle rollback reclaimed all 3 younger tags (0 leaks: 10+3=13)");
  Check(GetBits(aux.dut.spec_tag_o, 4, 4) == t1_tag, "T4b: SMT Thread 1 spec_tag untouched by T0 rollback");

  // T4c: S-mode context-switch CSR `saux6` read/write + per-thread flush
  aux.dut.csr_saux6_tid_i = 0;
  aux.dut.eval();
  Check(aux.dut.csr_saux6_rdata_o == 0x2B, "T4c: csr_saux6_rdata_o[0]==0x2B");

  aux.dut.csr_saux6_tid_i   = 0;
  aux.dut.csr_saux6_we_i    = 1;
  aux.dut.csr_saux6_wdata_i = 0x35;
  aux.Tick();
  aux.dut.csr_saux6_tid_i   = 1;
  aux.dut.csr_saux6_wdata_i = 0x1B;
  aux.Tick();
  aux.dut.csr_saux6_we_i = 0;

  aux.dut.csr_saux6_tid_i = 0; aux.dut.eval();
  Check(aux.dut.csr_saux6_rdata_o == 0x35, "T4c: S-mode CSR saux6[0] context-switch write/read==0x35");
  aux.dut.csr_saux6_tid_i = 1; aux.dut.eval();
  Check(aux.dut.csr_saux6_rdata_o == 0x1B, "T4c: S-mode CSR saux6[1] context-switch write/read==0x1B");

  // Flush Thread 1 -> reclaims t1_tag -> free_count back to 14!
  aux.dut.flush_i = 1; aux.dut.flush_all_i = 0; aux.dut.flush_tid_i = 1;
  aux.Tick();
  aux.dut.flush_i = 0;
  Check(aux.dut.free_count_o == 14, "T4c: T1 flush reclaimed t1_tag -> all 14 free tags conserved");
  std::printf("[PASS] T4: aux6 rename 4-wide fwd + 1-cycle rollback + SMT + S-mode CSR\n");
}

// ============================================================================
// T5: End-to-End CISC Variable-Length Pack (`aux6` + `Ztso` + 1..15B + LinMem)
// ============================================================================
void RunT5CiscContainerE2E() {
  VmFetchDut vmf;
  FeBridgeDut fb;
  Aux6Dut aux;
  vmf.Reset(); fb.Reset(); aux.Reset();

  // Activate cisc_varlen_reg_v2 manifest (mode=0x11, CAP_ZTSO | CAP_LINMEM_GUARD | CAP_AUX6_RENAME)
  constexpr uint32_t kCiscCaps = (1u << 8) | (1u << 15) | (1u << 20) | (1u << 22) | (1u << 23) | (1u << 24);
  fb.ActivatePack(0x11, 0x51251097u, kCiscCaps, /*req_ztso=*/true);
  Check(fb.fe.ztso_en_o == 1 && fb.fe.chimera_ztso_req_o == 1, "T5: CISC pack enabled Ztso");

  // Configure 66-bit LinMem guard (base=0x80000000, limit=0x10000)
  fb.fe.linmem_cfg_we_i = 1; fb.fe.linmem_cfg_en_i = 1;
  fb.fe.linmem_base_i = 0x80000000ULL; fb.fe.linmem_limit_i = 0x10000ULL;
  fb.Tick();
  fb.fe.linmem_cfg_we_i = 0;

  // Populate 4KiB cross-page CISC guest code stream & fetch via vm_fetch
  VmMemoryModel mem;
  mem.MapPage(0x10000ULL, 0x110ULL, true);
  mem.MapPage(0x11000ULL, 0x111ULL, true);
  mem.WriteBytes(0x10FF9ULL, {0x66, 0x67, 0xF0, 0x49, 0x0F, 0x58, 0x84,
                              0x20, 0x11, 0x22, 0x33, 0x44, 0xAA, 0xBB, 0xCC, 0x90});
  vmf.Redirect(0x11, 0x10FF9ULL, mem);
  for (int i = 0; i < 5; ++i) vmf.StepWithMem(mem);
  Check(vmf.dut.win_valid_bytes_o == 16 && vmf.dut.win_cross_page_o == 1,
        "T5: vm_fetch delivered cross-page 15B CISC window");

  // Refill warm UOC superblock for PC=0x10FF9 with 3 variable-length CISC ops:
  //   lane0: 15B ALU_ADDS (wr_aux6=1, ztso=0, guest_len=15)
  //   lane1: 3B  LINMEM LOAD (is_linmem=1, ztso=1, msz=3 [8B], imm=0x200, guest_len=3)
  //   lane2: 7B  BR_AUX6_CC (rd_aux6=1, guest_len=7)
  fb.fe.uoc_rf_valid_i       = 1;
  fb.fe.uoc_rf_pc_i          = vmf.dut.win_pc_o;
  fb.fe.uoc_rf_guest_bytes_i = 25;
  fb.fe.uoc_rf_guest_ops_i   = 3;
  fb.fe.uoc_rf_uop_valid_i   = 0x7u;
  // cls: lane0=ALU(0), lane1=LOAD(3), lane2=BRANCH(1)
  fb.fe.uoc_rf_uop_cls_i     = (0u) | (3u << 3) | (1u << 6);
  fb.fe.uoc_rf_uop_rd_i      = (5u) | (6u << 6) | (0u << 12);
  fb.fe.uoc_rf_uop_rs1_i     = (1u) | (2u << 6) | (5u << 12);
  fb.fe.uoc_rf_uop_rs2_i     = (2u) | (0u << 6) | (0u << 12);
  fb.fe.uoc_rf_uop_op_i      = (0u) | (0u << 6) | (0u << 12);
  fb.fe.uoc_rf_uop_msz_i     = (0u) | (3u << 3) | (0u << 6);
  fb.fe.uoc_rf_uop_use_imm_i = 0x2u;
  fb.fe.uoc_rf_uop_is_linmem_i = 0x2u;
  fb.fe.uoc_rf_uop_ztso_i    = 0x2u;
  fb.fe.uoc_rf_uop_wr_aux6_i = 0x1u;
  fb.fe.uoc_rf_uop_rd_aux6_i = 0x4u;
  fb.fe.uoc_rf_uop_guest_len_i = (15u) | (3u << 4) | (7u << 8);
  SetBits(fb.fe.uoc_rf_uop_imm_i, 64, 64, 0x80000000ULL + 0x200ULL);
  fb.Tick();
  fb.fe.uoc_rf_valid_i = 0;

  // Lookup warm UOC + pass live through uop_bridge + aux6_rename!
  fb.fe.uoc_lk_valid_i = 1;
  fb.fe.uoc_lk_pc_i    = vmf.dut.win_pc_o;
  fb.fe.fetch_exec_perm_ok_i = vmf.dut.win_exec_perm_ok_o;
  fb.ConnectFeToBridge(0, false, 0, 0, /*pack_meta=*/true);

  Check(fb.fe.uoc_hit_o == 1, "T5: warm CISC UOC hit");
  Check(fb.fe.emit_ztso_o == 0x2u, "T5: Ztso bit propagated on CISC memory lane");
  Check(fb.br.inj_valid_o == 1 && fb.br.inj_count_o == 3, "T5: bridge injected 3 CISC uops");
  Check(GetBits(fb.br.inj_guest_len_o, 0, 4) == 15 &&
        GetBits(fb.br.inj_guest_len_o, 4, 4) == 3 &&
        GetBits(fb.br.inj_guest_len_o, 8, 4) == 7,
        "T5: bridge propagated exact variable 15B/3B/7B guest_len");
  Check(fb.br.inj_wr_aux6_o == 0x1u && fb.br.inj_rd_aux6_o == 0x4u,
        "T5: bridge propagated exact wr_aux6/rd_aux6");
  Check((GetBits(fb.br.inj_bits_o, 0, 32) >> 16) == 0x4348u &&
        (GetBits(fb.br.inj_bits_o, 0, 32) & 0xFu) == 15u,
        "T5: guest_meta_pack_en packed 0x4348 + len=15 on inj_bits");

  // Feed bridge's live wr_aux6/rd_aux6 into aux6_rename + save checkpoint at CISC branch (lane 2)!
  aux.dut.alloc_tid_i     = 0;
  aux.dut.alloc_valid_i   = 0x7u;
  aux.dut.alloc_wr_aux6_i = fb.br.inj_wr_aux6_o;
  aux.dut.alloc_rd_aux6_i = fb.br.inj_rd_aux6_o;
  aux.dut.ckpt_save_i     = 1;
  aux.dut.ckpt_save_id_i  = 2;
  aux.dut.ckpt_save_tid_i = 0;
  aux.dut.eval();
  const uint8_t cisc_flag_tag = static_cast<uint8_t>(GetBits(aux.dut.alloc_wr_tag_o, 0, 4));
  const uint8_t br_rd_tag     = static_cast<uint8_t>(GetBits(aux.dut.alloc_rd_tag_o, 8, 4));
  Check(br_rd_tag == cisc_flag_tag, "T5: CISC BR_AUX6_CC consumed exact renamed flag tag from lane 0");
  aux.Tick();
  aux.dut.ckpt_save_i = 0; aux.dut.alloc_valid_i = 0;

  // Speculative wrong-path CISC flag write, then mispredict rollback -> 1-cycle recovery!
  aux.dut.alloc_valid_i = 0x1u; aux.dut.alloc_wr_aux6_i = 0x1u;
  aux.Tick();
  aux.dut.alloc_valid_i = 0;
  aux.dut.ckpt_restore_i = 1; aux.dut.ckpt_restore_id_i = 2;
  aux.Tick();
  aux.dut.ckpt_restore_i = 0;
  Check(GetBits(aux.dut.spec_tag_o, 0, 4) == cisc_flag_tag,
        "T5: CISC branch mispredict rolled aux6 back to exact pre-branch tag in 1 cycle");

  // Live 66-bit LinMem guard (I08): shrink limit WITHOUT flushing UOC -> immediate OOB trap!
  fb.fe.uoc_lk_valid_i = 0;
  fb.fe.linmem_cfg_we_i = 1; fb.fe.linmem_cfg_en_i = 1;
  fb.fe.linmem_base_i = 0x80000000ULL; fb.fe.linmem_limit_i = 0x100ULL; // < 0x200 + 8!
  fb.Tick();
  fb.fe.linmem_cfg_we_i = 0;
  fb.fe.uoc_lk_valid_i  = 1;
  fb.ConnectFeToBridge();
  Check(fb.fe.uoc_hit_o == 0 && fb.fe.oob_trap_o == 1 && fb.fe.trap_code_o == 24,
        "T5: I08 live 66-bit LinMem guard trapped OOB without UOC flush");
  Check(fb.br.inj_valid_o == 1 && fb.br.inj_count_o == 1 &&
        GetBits(fb.br.inj_bits_o, 0, 32) == 0x00000073u,
        "T5: bridge converted OOB into single precise trap slot");

  std::printf("[PASS] T5: E2E CISC varlen pack (15B/3B/7B + Ztso + aux6 rollback + 66b LinMem OOB)\n");
}

// ============================================================================
// T6: End-to-End Fixed-32b RISC-64 Pack (`aux6` + LDP/STP I05 + PMLEN16 + cause=22)
// ============================================================================
void RunT6Risc64ContainerE2E() {
  FeBridgeDut fb;
  fb.Reset();

  // First load CISC pack (mode=0x11) and fill UOC at 0x20000 to verify strict mode isolation!
  constexpr uint32_t kCiscCaps = (1u << 8) | (1u << 15) | (1u << 20);
  fb.ActivatePack(0x11, 0x51251097u, kCiscCaps, true);
  fb.fe.uoc_rf_valid_i = 1; fb.fe.uoc_rf_pc_i = 0x20000ULL;
  fb.fe.uoc_rf_guest_bytes_i = 4; fb.fe.uoc_rf_guest_ops_i = 1;
  fb.fe.uoc_rf_uop_valid_i = 0x1u; fb.fe.uoc_rf_uop_guest_len_i = 4u;
  fb.Tick();
  fb.fe.uoc_rf_valid_i = 0;

  // Switch live to risc64_fixed32_v2 pack (mode=0x22, ztso=0, CAP_PMLEN16 | CAP_SYS_INTERCEPT)
  constexpr uint32_t kRiscCaps = (1u << 15) | (1u << 20) | (1u << 21) | (1u << 22) | (1u << 23) | (1u << 24);
  fb.ActivatePack(0x22, 0xe0c6241eu, kRiscCaps, /*req_ztso=*/false);
  Check(fb.fe.ztso_en_o == 0, "T6: RISC-64 pack runs relaxed memory model (ztso_en==0)");

  // Cross-mode UOC isolation: PC=0x20000 filled under mode 0x11 MUST MISS under mode 0x22!
  fb.fe.uoc_lk_valid_i = 1; fb.fe.uoc_lk_pc_i = 0x20000ULL;
  fb.fe.eval();
  Check(fb.fe.uoc_hit_o == 0, "T6: strict mode_key UOC isolation (mode 0x11 never hits in 0x22)");
  fb.fe.uoc_lk_valid_i = 0;

  // T6a: Atomic 2-uop STP (store-pair) macro + 128b VEC + PMLEN16 tag metadata!
  //   lane0: ALU address calc (macro_first=1, macro_last=0 -> cont_next=1, store_auth=0)
  //   lane1: STORE pair commit (macro_first=0, macro_last=1 -> cont_prev=1, store_auth=1)
  //   lane2: 128b VEC vadd.vv (cls=7, op=1, macro_first=1, macro_last=1)
  fb.fe.uoc_rf_valid_i       = 1;
  fb.fe.uoc_rf_pc_i          = 0x30000ULL;
  fb.fe.uoc_rf_guest_bytes_i = 8;
  fb.fe.uoc_rf_guest_ops_i   = 2;
  fb.fe.uoc_rf_uop_valid_i   = 0x7u;
  fb.fe.uoc_rf_uop_cls_i     = (0u) | (4u << 3) | (7u << 6);
  fb.fe.uoc_rf_uop_rd_i      = (10u) | (0u << 6) | (4u << 12);
  fb.fe.uoc_rf_uop_rs1_i     = (2u)  | (10u << 6) | (1u << 12);
  fb.fe.uoc_rf_uop_rs2_i     = (3u)  | (11u << 6) | (2u << 12);
  fb.fe.uoc_rf_uop_op_i      = (0u)  | (0u << 6)  | (1u << 12);
  fb.fe.uoc_rf_uop_msz_i     = (0u)  | (3u << 3)  | (0u << 6);
  fb.fe.uoc_rf_uop_wr_aux6_i = 0x1u;
  fb.fe.uoc_rf_uop_store_auth_i      = 0x2u; // only macro_last!
  fb.fe.uoc_rf_uop_macro_cont_next_i = 0x1u; // lane0 -> lane1
  fb.fe.uoc_rf_uop_macro_cont_prev_i = 0x2u; // lane1 <- lane0
  fb.fe.uoc_rf_uop_guest_len_i       = (4u) | (4u << 4) | (4u << 8);
  fb.Tick();
  fb.fe.uoc_rf_valid_i = 0;

  fb.fe.uoc_lk_valid_i = 1; fb.fe.uoc_lk_pc_i = 0x30000ULL;
  // Enable PMLEN16 (ptr_pmm=3) with 8-bit pointer tag metadata 0xA5 on lane 1!
  fb.ConnectFeToBridge(/*sys_mask=*/0, /*ptr_en=*/true, /*pmm=*/3, /*tag_meta=*/(0xA5u << 8));
  Check(fb.fe.uoc_hit_o == 1, "T6a: RISC-64 warm UOC hit");
  Check(fb.fe.emit_macro_first_o == 0x5u && fb.fe.emit_macro_last_o == 0x6u,
        "T6a: atomic STP macro_first=0b101, macro_last=0b110 exact");
  Check(fb.fe.emit_store_auth_o == 0x2u, "T6a: I05 store_auth gated strictly to macro_last");
  Check(fb.br.inj_valid_o == 1 && fb.br.inj_count_o == 3, "T6a: bridge injected atomic STP + 128b VEC");
  Check(fb.br.inj_macro_first_o == 0x5u && fb.br.inj_macro_last_o == 0x6u,
        "T6a: bridge preserved exact macro_first/macro_last");
  Check(GetBits(fb.br.inj_guest_len_o, 0, 4) == 4 &&
        GetBits(fb.br.inj_guest_len_o, 4, 4) == 4 &&
        GetBits(fb.br.inj_guest_len_o, 8, 4) == 4,
        "T6a: bridge preserved fixed 4B guest_len");
  Check(((fb.br.inj_tag_valid_o >> 1) & 1u) == 1 &&
        GetBits(fb.br.inj_tag_pmm_o, 2, 2) == 3 &&
        GetBits(fb.br.inj_tag_meta_o, 8, 8) == 0xA5u,
        "T6a: PMLEN16 (pmm=3) pointer-tag metadata 0xA5 propagated on memory lane");

  // T6b: Negative I05 test — mid-macro STORE (!macro_last) directly into bridge MUST TRAP & squash!
  fb.br.emit_macro_last_i = 0x0u; // force mid-macro on lane 1 (UOP_STORE)!
  fb.br.eval();
  Check(fb.br.inj_valid_o == 1 && fb.br.inj_count_o == 2 &&
        GetBits(fb.br.inj_bits_o, 32, 32) == 0x00000073u,
        "T6b: I05 gate trapped mid-macro STORE on lane 1 and squashed lane 2!");

  // T6c: Guest `sys_intercept` (`cause=22`) traps cleanly & squashes younger lanes!
  // Warm UOC superblock with UOP_SYSTEM op=0 at lane 0 (exact guest PC) + younger ALU lanes 1..2
  fb.fe.uoc_lk_valid_i = 0;
  fb.fe.sys_intercept_mask_i = 0x1u; // intercept UOP_SYSTEM op 0 (SVC/SYSCALL)
  fb.fe.uoc_rf_valid_i = 1;
  fb.fe.uoc_rf_pc_i    = 0x30100ULL;
  fb.fe.uoc_rf_uop_valid_i = 0x7u;
  // lane0: SYSTEM op=0 (intercepted!), lane1..2: ALU (must be squashed!)
  fb.fe.uoc_rf_uop_cls_i = (5u) | (0u << 3) | (0u << 6);
  fb.fe.uoc_rf_uop_op_i  = 0;
  fb.fe.uoc_rf_uop_macro_cont_next_i = 0;
  fb.fe.uoc_rf_uop_macro_cont_prev_i = 0;
  fb.fe.uoc_rf_uop_store_auth_i      = 0;
  fb.fe.uoc_rf_uop_guest_len_i       = (4u) | (4u << 4) | (4u << 8);
  fb.Tick();
  fb.fe.uoc_rf_valid_i = 0;

  fb.fe.uoc_lk_valid_i = 1; fb.fe.uoc_lk_pc_i = 0x30100ULL;
  fb.ConnectFeToBridge(/*sys_mask=*/0x1u);
  Check(fb.fe.sys_intercept_hit_o == 1 && fb.fe.emit_sys_intercept_o == 0x1u &&
        fb.fe.sys_intercept_pc_o == 0x30100ULL,
        "T6c: v25_fe warm UOC detected sys_intercept on lane 0 with exact guest_pc=0x30100");
  Check(fb.br.inj_valid_o == 1 && fb.br.inj_count_o == 1,
        "T6c: bridge converted lane 0 to cause=22 trap & squashed younger lanes 1..2");
  Check(fb.br.inj_sys_intercept_o == 0x1u &&
        GetBits(fb.br.inj_bits_o, 0, 32) == 0x00000073u,
        "T6c: bridge emitted precise sys_intercept cause=22 trap marker on lane 0");

  // Also test cold-path multi-lane sys_intercept on lane 1 directly into bridge:
  // preserves older lane 0, traps lane 1 with cause=22, squashes younger lane 2!
  fb.br.emit_valid_i         = 0x7u;
  fb.br.emit_class_i         = (0u) | (5u << 3) | (0u << 6);
  fb.br.emit_op_i            = 0;
  fb.br.emit_sys_intercept_i = 0x2u;
  SetBits(fb.br.emit_pc_i, 0, 64, 0x30200ULL);
  SetBits(fb.br.emit_pc_i, 64, 64, 0x30204ULL);
  SetBits(fb.br.emit_pc_i, 128, 64, 0x30208ULL);
  fb.br.eval();
  Check(fb.br.inj_valid_o == 1 && fb.br.inj_count_o == 2 &&
        fb.br.inj_sys_intercept_o == 0x2u &&
        GetBits(fb.br.inj_pc_o, 64, 64) == 0x30204ULL &&
        GetBits(fb.br.inj_bits_o, 32, 32) == 0x00000073u,
        "T6c: bridge preserved lane 0, trapped lane 1 (PC=0x30204) cause=22, squashed lane 2");

  std::printf("[PASS] T6: E2E RISC-64 pack (atomic STP I05 + PMLEN16 + 128b VEC + sys_intercept cause=22)\n");
}

// ============================================================================
// T7: Coherent SMC Invalidation + FENCE.I + BPU Redirect + Mode-Key Switch
// ============================================================================
void RunT7SmcAndFlush() {
  VmFetchDut vmf;
  FeBridgeDut fb;
  vmf.Reset(); fb.Reset();

  constexpr uint32_t kCiscCaps = (1u << 8) | (1u << 15) | (1u << 20);
  fb.ActivatePack(0x11, 0x51251097u, kCiscCaps, true);

  VmMemoryModel mem;
  mem.MapPage(0x60000ULL, 0x601ULL, true);
  mem.WriteBytes(0x60000ULL, {0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88});

  vmf.Redirect(0x11, 0x60000ULL, mem);
  for (int i = 0; i < 3; ++i) vmf.StepWithMem(mem);
  Check(vmf.dut.win_valid_o == 1 && vmf.WinByte(0) == 0x11 && vmf.WinByte(3) == 0x44,
        "T7: initial guest code fetched into vm_fetch window");

  // Fill UOC at 0x60000 & confirm warm hit
  fb.fe.uoc_rf_valid_i = 1; fb.fe.uoc_rf_pc_i = 0x60000ULL;
  fb.fe.uoc_rf_guest_bytes_i = 4; fb.fe.uoc_rf_guest_ops_i = 1;
  fb.fe.uoc_rf_uop_valid_i = 0x1u; fb.fe.uoc_rf_uop_guest_len_i = 4u;
  fb.Tick();
  fb.fe.uoc_rf_valid_i = 0;
  fb.fe.uoc_lk_valid_i = 1; fb.fe.uoc_lk_pc_i = 0x60000ULL; fb.fe.eval();
  Check(fb.fe.uoc_hit_o == 1, "T7: warm UOC hits before SMC");

  // Self-modifying code patches memory at 0x60000 AND pulses SMC snoop!
  mem.WriteBytes(0x60000ULL, {0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x12, 0x34});
  vmf.dut.smc_inv_valid_i = 1; vmf.dut.smc_inv_addr_i = 0x60000ULL;
  fb.fe.coh_inv_valid_i   = 1; fb.fe.coh_inv_addr_i   = 0x60000ULL;
  fb.fe.eval();
  Check(fb.fe.uoc_hit_o == 0, "T7: same-cycle SMC snoop immediately suppresses UOC hit");
  vmf.StepWithMem(mem);
  fb.Tick();
  vmf.dut.smc_inv_valid_i = 0;
  fb.fe.coh_inv_valid_i   = 0;

  Check(vmf.dut.win_valid_o == 0 && vmf.dut.q_count_o == 0, "T7: SMC flushed vm_fetch 32B byte queue");
  fb.fe.eval();
  Check(fb.fe.uoc_hit_o == 0, "T7: SMC invalidated UOC on next cycle");

  // Re-fetch automatically pulls the NEW self-modified bytes from L1I!
  for (int i = 0; i < 3; ++i) vmf.StepWithMem(mem);
  Check(vmf.dut.win_valid_o == 1 && vmf.WinByte(0) == 0xAA && vmf.WinByte(3) == 0xDD,
        "T7: vm_fetch re-fetched patched SMC bytes (0xAA..0xDD)");

  // BPU predicted-taken redirect cleanly flushes queue & redirects PC
  mem.WriteBytes(0x60200ULL, {0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04});
  vmf.dut.bpu_pred_taken_i  = 1;
  vmf.dut.bpu_pred_target_i = 0x60200ULL;
  vmf.StepWithMem(mem);
  vmf.dut.bpu_pred_taken_i = 0;
  Check(vmf.dut.win_pc_o == 0x60200ULL && vmf.dut.q_count_o == 0, "T7: BPU redirect flushed & set PC=0x60200");
  for (int i = 0; i < 3; ++i) vmf.StepWithMem(mem);
  Check(vmf.WinByte(0) == 0xDE && vmf.WinByte(3) == 0xEF, "T7: fetched bytes at BPU target 0x60200");

  // FENCE.I flush + mode_key switch back to native (0)
  vmf.dut.fence_i_i = 1;
  vmf.StepWithMem(mem);
  vmf.dut.fence_i_i = 0;
  Check(vmf.dut.q_count_o == 0 && vmf.dut.win_valid_o == 0, "T7: FENCE.I flushed byte queue");

  vmf.dut.mode_key_i = 0;
  vmf.StepWithMem(mem);
  Check(vmf.dut.native_bypass_o == 1 && vmf.dut.win_valid_o == 0,
        "T7: mode_key switch -> 0 cleanly returned to 0-cycle native bypass");

  std::printf("[PASS] T7: Coherent SMC invalidation + BPU redirect + FENCE.I + mode_key switch\n");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  RunT1NativeBypass();
  RunT2VmFetchCrossPage();
  RunT3ParseVmV2();
  RunT4Aux6Rename();
  RunT5CiscContainerE2E();
  RunT6Risc64ContainerE2E();
  RunT7SmcAndFlush();

  std::printf("\n=== tb_chimera_v25_vm_container SUMMARY: %d checks, %d errors ===\n",
              g_checks, g_errors);
  if (g_errors != 0) {
    std::fprintf(stderr, "FAIL: tb_chimera_v25_vm_container had %d errors!\n", g_errors);
    return 1;
  }
  std::printf("ALL_TESTS_PASSED\n");
  return 0;
}
