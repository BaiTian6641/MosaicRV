// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 19B Track D — Dual-Frontend Co-Execution, Native UOC Reuse &
// Generic Virtualization/Security Bridge Verification Testbench
// (`sim/tb/tb_dual_fe_coexec.cpp`)
// ============================================================================
// Verifies ALL Track D objectives on LIVE Verilated RTL:
//   * D1 (`Vmosaic_chimera_v25_fe`):
//       - Default `native_uoc_en_i=0` backwards-compatible 0-cycle Native bypass.
//       - `native_uoc_en_i=1` Native RVA23 UOC reuse (`mode_key==0`, 0 extra SRAM):
//         miss, refill, warm hit (explicit + auto-lookup), suppression of duplicate
//         raw bypass, strict `vmid`/`asid`/`code_gen`/`exec_perm`/cross-mode/`coh_inv`
//         /`fence_i` isolation, and `chimera_ztso_req_o` signaling.
//   * D2 (`Vmosaic_dual_fe_arb` + `Vmosaic_chimera_v25_fe` + `Vmosaic_smt_core`):
//       - Simultaneous same-cycle Native Host + Chimera Guest co-issue (shared-backend
//         & dual-backend SMT modes) with strict per-lane `{fe_src, hart_id, vmid, asid}`.
//       - All 4 QoS modes (`RR`, `HOST_PRIO` + 0-cycle VM-Exit preemption, `WEIGHTED`,
//         `PRESSURE`) with bounded anti-starvation fairness.
//       - Non-blocking cross-hart SMC `coh_inv` propagation from Host store/`fence.i`
//         into live Guest Chimera UOC (0-cycle invalidation + backpressured FIFO +
//         fail-closed global fence escalation).
//       - LIVE `Vmosaic_smt_core` (`ENABLE_DUAL_FE_HOOK=1`) simultaneous Host-H0
//         (Native RV64) + Guest-H1 (Chimera v2.5 -> Bridge -> Dual-FE Arbiter -> H1)
//         co-execution & live H0-store -> H1-UOC SMC invalidation.
//   * D3 (`Vmosaic_chimera_v25_fe` + `Vmosaic_chimera_uop_bridge` + `Vmosaic_smt_core`):
//       - `sys_intercept_mask_i` precise lane-k trap (`fetch_fault_cause=22`,
//         `EXC_VIRTUAL_INSN`) preserving older lanes 0..k-1 & squashing k+1..3
//         (verified at FE, Bridge, AND live `mosaic_smt_core` H1 ROB head!).
//       - `amocas.q` 16B quadword (`mem_size=4`) preservation on `UOP_LOAD`/`UOP_STORE`.
//       - Generic CFI trap bridge (`CAUSE_SW_CHECK=18` for landing-pad & shadow-stack
//         failures, verified at Bridge AND live `mosaic_smt_core` H1 ROB head!) and
//         compacted pointer-tag/masking `TAG_META` passthrough.
//
// Strictly R01- & I09-compliant (zero external ISA or vendor names).
//
// Build (from repo root after generating W4_STD manifest into build/wave19b_reg/sku_W4_STD):
//   verilator --cc -Wall -Wno-DECLFILENAME -Ibuild/wave19b_reg/sku_W4_STD/rtl \
//     -Irtl/common -Irtl/core -y rtl/core -y rtl/common --prefix Vfe \
//     --Mdir build/wave19b_dualfe/fe --top-module mosaic_chimera_v25_fe \
//     rtl/core/mosaic_chimera_v25_fe.sv
//   verilator --cc -Wall -Wno-DECLFILENAME -Ibuild/wave19b_reg/sku_W4_STD/rtl \
//     -Irtl/common -Irtl/core -y rtl/core -y rtl/common --prefix Vbr \
//     --Mdir build/wave19b_dualfe/br --top-module mosaic_chimera_uop_bridge \
//     rtl/core/mosaic_chimera_uop_bridge.sv
//   verilator --cc -Wall -Wno-DECLFILENAME -Ibuild/wave19b_reg/sku_W4_STD/rtl \
//     -Irtl/common -Irtl/core -y rtl/core -y rtl/common --prefix Varb \
//     --Mdir build/wave19b_dualfe/arb --top-module mosaic_dual_fe_arb \
//     rtl/core/mosaic_dual_fe_arb.sv
//   verilator --cc -Wall -Wno-DECLFILENAME -DW4_ENFORCE_SKU_GEOM \
//     -Ibuild/wave19b_reg/sku_W4_STD/rtl -Irtl/common -Irtl/core -y rtl/core -y rtl/common \
//     -GENABLE_DUAL_FE_HOOK=1 --prefix Vsmt --Mdir build/wave19b_dualfe/smt \
//     --top-module mosaic_smt_core rtl/core/mosaic_pkg.sv rtl/core/mosaic_uop_pkg.sv \
//     rtl/core/mosaic_ztso_snoop.sv rtl/core/mosaic_smt_core.sv
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <type_traits>
#include <vector>

#include "Vfe.h"
#include "Vbr.h"
#include "Varb.h"
#include "Vsmt.h"

namespace {

constexpr uint32_t kHwCapsFull = 0x000FFFFFu;
constexpr uint32_t kCtlBits    = 385u;
constexpr uint64_t kRamBase    = 0x80000000ULL;
constexpr uint64_t kRamSize    = 0x00020000ULL;

// Exact bit positions within packed mosaic_pkg::decode_ctl_t (385 bits)
constexpr uint32_t kCtlLsbValid       = 384u;
constexpr uint32_t kCtlLsbIllegal     = 383u;
constexpr uint32_t kCtlLsbRd          = 359u;
constexpr uint32_t kCtlLsbUsesAlu     = 288u;
constexpr uint32_t kCtlLsbRegWrite    = 287u;
constexpr uint32_t kCtlLsbMemKind     = 284u;
constexpr uint32_t kCtlLsbMemSize     = 281u;
constexpr uint32_t kCtlLsbAmoOp       = 276u;
constexpr uint32_t kCtlLsbAmoAq       = 275u;
constexpr uint32_t kCtlLsbAmoRl       = 274u;
constexpr uint32_t kCtlLsbIsSystem    = 255u;
constexpr uint32_t kCtlLsbIsEcall     = 254u;
constexpr uint32_t kCtlLsbIsEbreak    = 253u;
constexpr uint32_t kCtlLsbFetchFault  = 250u;
constexpr uint32_t kCtlLsbFaultCause  = 245u;
constexpr uint32_t kCtlLsbIsFp        = 216u;
constexpr uint32_t kCtlLsbFpOp        = 210u;
constexpr uint32_t kCtlLsbFpFmt       = 209u;
constexpr uint32_t kCtlLsbFpRm        = 206u;
constexpr uint32_t kCtlLsbFpDstFp     = 205u;
constexpr uint32_t kCtlLsbFpSrc1Fp    = 204u;
constexpr uint32_t kCtlLsbFpSrc2Fp    = 203u;
constexpr uint32_t kCtlLsbFpModState  = 200u;
constexpr uint32_t kCtlLsbIsVec       = 199u;
constexpr uint32_t kCtlLsbVecClass    = 194u;
constexpr uint32_t kCtlLsbVecKind     = 191u;
constexpr uint32_t kCtlLsbVecVd       = 168u;
constexpr uint32_t kCtlLsbVecFamily   = 152u;
constexpr uint32_t kCtlLsbVecOp       = 148u;
constexpr uint32_t kCtlLsbVecEewSew   = 129u;

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_SYSTEM = 5;
constexpr uint8_t UOP_FP     = 6;
constexpr uint8_t UOP_VEC    = 7;

constexpr uint8_t QOS_RR        = 0;
constexpr uint8_t QOS_HOST_PRIO = 1;
constexpr uint8_t QOS_WEIGHTED  = 2;
constexpr uint8_t QOS_PRESSURE  = 3;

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
void SetBits(T& v, uint32_t lsb, uint32_t w, uint64_t val) {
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

template <typename T>
uint64_t GetBits(const T& v, uint32_t lsb, uint32_t w) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t m = (w == 64u) ? ~0ULL : ((1ULL << w) - 1ULL);
    return (static_cast<uint64_t>(v) >> lsb) & m;
  } else {
    uint64_t out = 0;
    for (uint32_t i = 0; i < w; ++i) {
      const uint32_t b = lsb + i;
      if ((v[b >> 5] >> (b & 31u)) & 1u) out |= (1ULL << i);
    }
    return out;
  }
}

// RV64I instruction encoders for Host-H0 Native RVA23 stream
static inline uint32_t rv_addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return ((uint32_t(imm12) & 0xFFFu) << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x13u;
}
static inline uint32_t rv_add(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return (0u << 25) | (rs2 << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x33u;
}
static inline uint32_t rv_sd(uint32_t rs2, uint32_t rs1, int32_t imm12) {
  uint32_t u = uint32_t(imm12) & 0xFFFu;
  return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (3u << 12) |
         ((u & 0x1Fu) << 7) | 0x23u;
}
static inline uint32_t rv_auipc(uint32_t rd, uint32_t imm20) {
  return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | 0x17u;
}
static inline uint32_t rv_jal(uint32_t rd, int32_t off) {
  uint32_t u = uint32_t(off);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
         (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
}

// -----------------------------------------------------------------------------
// Helper wrappers for Vfe, Vbr, Varb
// -----------------------------------------------------------------------------
struct FeHarness {
  Vfe dut;

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void Reset() {
    dut.clk_i = 0; dut.rst_n_i = 0;
    dut.mode_key_i = 0; dut.vmid_i = 0; dut.hw_caps_i = kHwCapsFull;
    dut.flush_i = 0; dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.native_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) dut.native_insn_i[i] = 0;
    dut.cfg_valid_i = 0; dut.cfg_op_i = 0; dut.cfg_idx_i = 0;
    dut.cfg_subword_i = 0; dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0; dut.xcmd_op_i = 0; dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0; dut.linmem_cfg_en_i = 0;
    dut.linmem_base_i = 0; dut.linmem_limit_i = 0;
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
    ClearRefill();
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

  void ClearRefill() {
    dut.uoc_rf_valid_i = 0; dut.uoc_rf_pc_i = 0;
    dut.uoc_rf_sp_entry_i = 0; dut.uoc_rf_sp_exit_i = 0;
    dut.uoc_rf_guest_bytes_i = 0; dut.uoc_rf_guest_ops_i = 0;
    dut.uoc_rf_tail_kind_i = 0; dut.uoc_rf_branch_tgt_pc_i = 0;
    dut.uoc_rf_uop_valid_i = 0; dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0;
    dut.uoc_rf_uop_rd_i = 0; dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0;
    dut.uoc_rf_uop_rs3_i = 0; dut.uoc_rf_uop_op_i = 0;
    dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_amo_i = 0;
    dut.uoc_rf_uop_amo_aq_i = 0; dut.uoc_rf_uop_amo_rl_i = 0;
    dut.uoc_rf_uop_is_linmem_i = 0; dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0;
    dut.uoc_rf_uop_ztso_i = 0; dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0;
    dut.uoc_rf_uop_ext_alu_i = 0; dut.uoc_rf_uop_store_auth_i = 0;
    dut.uoc_rf_uop_macro_cont_prev_i = 0; dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
  }

  void ActivateGuestPack(uint8_t mode_key, uint32_t hash, bool req_ztso) {
    auto xcmd = [&](uint8_t op) {
      dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; Tick(); dut.xcmd_valid_i = 0;
    };
    auto cfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx;
      dut.cfg_subword_i = sw; dut.cfg_data_i = d; Tick(); dut.cfg_valid_i = 0;
    };
    dut.mode_key_i = mode_key;
    xcmd(1); // STAGE
    cfg(3, 0, 0, (uint64_t(hash) << 32) | uint64_t(hash));
    const uint64_t caps = req_ztso ? 0x100ULL : 0ULL;
    cfg(3, 0, 1, (caps << 32) | 0x43484D34ULL); // CHIMERA_MANIFEST_MAGIC_V2
    cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
    cfg(3, 0, 3, (1ULL << 3) | (req_ztso ? 1ULL : 0ULL));
    xcmd(2); // VALIDATE
    xcmd(3); // ACTIVATE
    for (int i = 0; i < 16 && dut.pack_state_o != 3; ++i) Tick();
    xcmd(4); // ENTER
  }
};

struct ArbHarness {
  Varb dut;

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }

  void Reset() {
    dut.clk_i = 0; dut.rst_n_i = 0;
    dut.qos_mode_i = QOS_RR; dut.coexec_en_i = 1; dut.dual_backend_en_i = 0;
    dut.host_weight_i = 2; dut.guest_weight_i = 2; dut.max_wait_i = 4;
    dut.vmexit_quiesce_guest_i = 0; dut.enforce_domain_sep_i = 0;
    dut.host_valid_i = 0; dut.host_lane_mask_i = 0;
    for (int i = 0; i < 8; ++i) { dut.host_pc_i[i] = 0; dut.host_payload_i[i] = 0; }
    dut.host_hart_id_i = 0; dut.host_vmid_i = 0; dut.host_asid_i = 0x100;
    dut.host_occ_i = 0; dut.host_vmexit_urgent_i = 0;
    dut.guest_valid_i = 0; dut.guest_lane_mask_i = 0;
    for (int i = 0; i < 8; ++i) { dut.guest_pc_i[i] = 0; dut.guest_payload_i[i] = 0; }
    dut.guest_hart_id_i = 1; dut.guest_vmid_i = 5; dut.guest_asid_i = 0x200;
    dut.guest_occ_i = 0; dut.guest_from_uoc_i = 0;
    dut.host_store_valid_i = 0; dut.host_store_addr_i = 0;
    dut.host_fence_i_i = 0; dut.guest_uoc_inv_ready_i = 1;
    dut.out_ready_i = 1; dut.h0_issue_ready_i = 1; dut.h1_issue_ready_i = 1;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1; Tick();
  }
};

void ClearBridge(Vbr& br) {
  br.clk_i = 0; br.rst_n_i = 1; br.flush_i = 0; br.inj_ready_i = 1;
  br.chimera_active_i = 0;
  br.emit_valid_i = 0; br.emit_class_i = 0; br.emit_domain_i = 0;
  br.emit_rd_i = 0; br.emit_rs1_i = 0; br.emit_rs2_i = 0; br.emit_rs3_i = 0;
  for (int i = 0; i < 8; ++i) { br.emit_imm_i[i] = 0; br.emit_pc_i[i] = 0; }
  br.emit_op_i = 0; br.emit_mem_size_i = 0; br.emit_aux_ctrl_i = 0;
  br.emit_use_imm_i = 0; br.emit_is_amo_i = 0; br.emit_amo_aq_i = 0; br.emit_amo_rl_i = 0;
  br.emit_is_ext_alu_i = 0; br.emit_op_flag0_i = 0; br.emit_op_flag1_i = 0;
  br.trap_valid_i = 0; br.oob_trap_i = 0; br.trap_pc_i = 0;
  br.sys_intercept_mask_i = 0; br.emit_sys_intercept_i = 0;
  br.cfi_trap_en_i = 0; br.cfi_trap_valid_i = 0; br.cfi_trap_kind_i = 0;
  br.emit_cfi_fail_i = 0;
  br.ptr_mask_en_i = 0; br.ptr_pmm_i = 0; br.emit_tag_meta_i = 0;
}

// Copy FE emit signals into Bridge inputs cleanly
void ConnectFeToBridge(const Vfe& fe, Vbr& br, bool active,
                       uint32_t sys_mask, bool cfi_en, uint8_t cfi_fail) {
  ClearBridge(br);
  br.chimera_active_i     = active ? 1 : 0;
  br.emit_valid_i         = fe.emit_valid_o;
  br.emit_class_i         = fe.emit_class_o;
  br.emit_domain_i        = fe.emit_domain_o;
  br.emit_rd_i            = fe.emit_rd_o;
  br.emit_rs1_i           = fe.emit_rs1_o;
  br.emit_rs2_i           = fe.emit_rs2_o;
  br.emit_rs3_i           = fe.emit_rs3_o;
  for (int i = 0; i < 8; ++i) {
    br.emit_imm_i[i]      = fe.emit_imm_o[i];
    br.emit_pc_i[i]       = fe.emit_pc_o[i];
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
  br.cfi_trap_en_i        = cfi_en ? 1 : 0;
  br.emit_cfi_fail_i      = cfi_fail;
  br.eval();
}

// =============================================================================
// SUITE D1: Native RVA23 Uop-Cache Reuse & chimera_ztso_req_o
// =============================================================================
void RunSuiteD1() {
  FeHarness fe;
  fe.Reset();

  // T1.1: Default native_uoc_en_i=0 -> strict 0-cycle Native bypass
  fe.dut.mode_key_i = 0;
  fe.dut.native_uoc_en_i = 0;
  fe.dut.native_valid_i = 0xF;
  SetBits(fe.dut.native_pc_i, 0, 64, 0x80001000ULL);
  SetBits(fe.dut.native_insn_i, 0, 32, rv_addi(1, 0, 42));
  fe.dut.eval();
  Check(fe.dut.native_bypass_o == 1, "D1.1 native_bypass_o=1 in mode_key=0");
  Check(fe.dut.native_uoc_hit_o == 0, "D1.1 native_uoc_hit_o=0 when native_uoc_en_i=0");
  Check(fe.dut.native_out_valid_o == 0xF, "D1.1 raw native bypass passes through");
  Check(fe.dut.chimera_ztso_req_o == 0, "D1.1 chimera_ztso_req_o=0 in Native mode");

  // T1.2: Enable Native UOC Reuse (mode_key==0, native_uoc_en_i=1, zero extra SRAM!)
  fe.dut.native_uoc_en_i = 1;
  fe.dut.vmid_i = 3;
  fe.dut.fetch_asid_i = 0x11;
  fe.dut.fetch_code_gen_i = 7;
  fe.dut.fetch_exec_perm_ok_i = 1;
  fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0 && fe.dut.native_uoc_hit_o == 0, "D1.2 cold native miss");
  Check(fe.dut.native_out_valid_o == 0xF, "D1.2 cold native miss falls back to raw bypass");
  fe.Tick(); // registers miss in o_uc_miss_ctr_o
  Check(fe.dut.o_uc_miss_ctr_o >= 1, "D1.2 native UOC miss counted");

  // Refill 4 decoded Native RVA23 uops at PC 0x80001000 under mode_key=0
  fe.dut.native_valid_i = 0;
  fe.dut.uoc_rf_valid_i = 1;
  fe.dut.uoc_rf_pc_i = 0x80001000ULL;
  fe.dut.uoc_rf_guest_bytes_i = 16;
  fe.dut.uoc_rf_guest_ops_i = 4;
  fe.dut.uoc_rf_uop_valid_i = 0xF;
  SetBits(fe.dut.uoc_rf_uop_cls_i, 0, 3, UOP_ALU);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 3, 3, UOP_ALU);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 6, 3, UOP_LOAD);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 9, 3, UOP_ALU);
  SetBits(fe.dut.uoc_rf_uop_rd_i,  0, 6, 5);
  SetBits(fe.dut.uoc_rf_uop_rd_i,  6, 6, 6);
  SetBits(fe.dut.uoc_rf_uop_rd_i, 12, 6, 7);
  SetBits(fe.dut.uoc_rf_uop_rd_i, 18, 6, 8);
  SetBits(fe.dut.uoc_rf_uop_use_imm_i, 0, 4, 0xF);
  SetBits(fe.dut.uoc_rf_uop_imm_i,  0, 64, 100);
  SetBits(fe.dut.uoc_rf_uop_imm_i, 64, 64, 200);
  fe.Tick();
  fe.ClearRefill();
  Check(fe.dut.o_uc_fill_ctr_o == 1, "D1.2 native UOC refill succeeded (0 extra SRAM)");

  // Warm hit via auto-lookup on native_valid_i[0] + native_pc_i[0]
  fe.dut.native_valid_i = 0xF;
  SetBits(fe.dut.native_pc_i, 0, 64, 0x80001000ULL);
  fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 1 && fe.dut.native_uoc_hit_o == 1, "D1.2 warm Native UOC hit via auto-lookup");
  Check(fe.dut.emit_valid_o == 0xF, "D1.2 4 native uops streamed from reused UOC");
  Check(GetBits(fe.dut.emit_rd_o, 0, 6) == 5 && GetBits(fe.dut.emit_rd_o, 18, 6) == 8, "D1.2 exact rd preserved");
  Check(GetBits(fe.dut.emit_imm_o, 0, 64) == 100, "D1.2 exact imm0 preserved");
  Check(fe.dut.native_out_valid_o == 0, "D1.2 raw native bypass suppressed on UOC hit (no double-issue)");
  fe.Tick();
  Check(fe.dut.o_uc_hit_ctr_o == 1, "D1.2 native UOC hit counter incremented");

  // T1.3: Strict VMID / ASID / code_gen / exec_perm / cross-mode / SMC isolation
  fe.dut.vmid_i = 4; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0 && fe.dut.native_uoc_hit_o == 0, "D1.3 VMID mismatch misses Native UOC");
  fe.dut.vmid_i = 3; fe.dut.fetch_asid_i = 0x12; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0, "D1.3 ASID mismatch misses Native UOC");
  fe.dut.fetch_asid_i = 0x11; fe.dut.fetch_code_gen_i = 8; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0, "D1.3 code_gen mismatch misses Native UOC");
  fe.dut.fetch_code_gen_i = 7; fe.dut.fetch_exec_perm_ok_i = 0; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0, "D1.3 NX exec_perm=0 misses Native UOC");
  fe.dut.fetch_exec_perm_ok_i = 1; fe.dut.eval();
  Check(fe.dut.native_uoc_hit_o == 1, "D1.3 original Native context still hits");

  // SMC coh_inv_valid_i blocks same-cycle hit and clears entry next cycle
  fe.dut.coh_inv_valid_i = 1; fe.dut.coh_inv_addr_i = 0x80001000ULL; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0 && fe.dut.native_uoc_hit_o == 0, "D1.3 coh_inv blocks same-cycle Native UOC hit");
  fe.Tick();
  fe.dut.coh_inv_valid_i = 0; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0, "D1.3 coh_inv cleared Native UOC entry next cycle");

  // Cross-mode isolation: Guest fill under mode_key=1 MUST NOT hit Native mode_key=0
  fe.dut.native_valid_i = 0;
  fe.ActivateGuestPack(1, 0xCAFE19B1u, true /*req_ztso*/);
  Check(fe.dut.chimera_entered_o == 1, "D1.4 Guest pack entered");
  Check(fe.dut.chimera_ztso_req_o == 1, "D1.4 chimera_ztso_req_o=1 for Ztso guest profile");
  fe.dut.uoc_rf_valid_i = 1; fe.dut.uoc_rf_pc_i = 0x80002000ULL; fe.dut.uoc_rf_uop_valid_i = 0x3;
  fe.Tick(); fe.ClearRefill();
  fe.dut.uoc_lk_valid_i = 1; fe.dut.uoc_lk_pc_i = 0x80002000ULL; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 1, "D1.4 Guest UOC hit in mode_key=1");
  // Switch immediately to Native mode_key=0 -> ZERO cross-mode hit, chimera_ztso_req_o drops to 0!
  fe.dut.mode_key_i = 0; fe.dut.native_uoc_en_i = 1; fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0 && fe.dut.native_uoc_hit_o == 0, "D1.4 Guest UOC entry NEVER hits in Native mode");
  Check(fe.dut.chimera_ztso_req_o == 0, "D1.4 chimera_ztso_req_o=0 immediately on switch to Native");

  // Non-Ztso guest profile -> chimera_ztso_req_o == 0
  fe.dut.uoc_lk_valid_i = 0;
  fe.ActivateGuestPack(2, 0xCAFE19B2u, false /*req_ztso*/);
  Check(fe.dut.chimera_entered_o == 1 && fe.dut.chimera_ztso_req_o == 0,
        "D1.4 chimera_ztso_req_o=0 for non-Ztso guest profile");
}

// =============================================================================
// SUITE D2 (Arbiter + Cross-Hart SMC wired live to Chimera FE)
// =============================================================================
void RunSuiteD2ArbAndSmc() {
  ArbHarness arb;
  arb.Reset();

  // T2.1: Shared-backend simultaneous same-cycle co-issue (2 Host + 2 Guest -> 4 lanes)
  arb.dut.qos_mode_i = QOS_RR;
  arb.dut.coexec_en_i = 1;
  arb.dut.dual_backend_en_i = 0;
  arb.dut.host_valid_i = 1; arb.dut.host_lane_mask_i = 0b0011; // 2 lanes
  arb.dut.host_hart_id_i = 0; arb.dut.host_vmid_i = 0; arb.dut.host_asid_i = 0x1111;
  SetBits(arb.dut.host_pc_i, 0, 64, 0x80000100ULL);
  SetBits(arb.dut.host_pc_i, 64, 64, 0x80000104ULL);
  SetBits(arb.dut.host_payload_i, 0, 64, 0xAAAA0001ULL);
  SetBits(arb.dut.host_payload_i, 64, 64, 0xAAAA0002ULL);

  arb.dut.guest_valid_i = 1; arb.dut.guest_lane_mask_i = 0b1010; // 2 non-contiguous lanes
  arb.dut.guest_hart_id_i = 1; arb.dut.guest_vmid_i = 7; arb.dut.guest_asid_i = 0x2222;
  SetBits(arb.dut.guest_pc_i, 64, 64, 0x90000200ULL);
  SetBits(arb.dut.guest_pc_i, 192, 64, 0x90000208ULL);
  SetBits(arb.dut.guest_payload_i, 64, 64, 0xBBBB0001ULL);
  SetBits(arb.dut.guest_payload_i, 192, 64, 0xBBBB0003ULL);
  arb.dut.eval();

  Check(arb.dut.grant_host_o == 1 && arb.dut.grant_guest_o == 1 && arb.dut.coissue_same_cyc_o == 1,
        "D2.1 simultaneous same-cycle Native+Chimera co-issue (2+2=4)");
  Check(arb.dut.out_lane_valid_o == 0xF, "D2.1 all 4 packed output lanes valid");
  Check(arb.dut.out_lane_fe_src_o == 0b1100, "D2.1 strict fe_src tags (lanes 0..1 Host, 2..3 Guest)");
  Check(GetBits(arb.dut.out_lane_hart_id_o, 0, 2) == 0 && GetBits(arb.dut.out_lane_hart_id_o, 4, 2) == 1,
        "D2.1 strict per-lane hart_id tagging");
  Check(GetBits(arb.dut.out_lane_vmid_o, 0, 8) == 0 && GetBits(arb.dut.out_lane_vmid_o, 16, 8) == 7,
        "D2.1 strict per-lane vmid tagging");
  Check(GetBits(arb.dut.out_lane_asid_o, 0, 16) == 0x1111 && GetBits(arb.dut.out_lane_asid_o, 32, 16) == 0x2222,
        "D2.1 strict per-lane asid tagging");
  Check(GetBits(arb.dut.out_lane_pc_o, 128, 64) == 0x90000200ULL &&
        GetBits(arb.dut.out_lane_pc_o, 192, 64) == 0x90000208ULL,
        "D2.1 guest lanes cleanly compacted with exact PCs");
  arb.Tick();
  Check(arb.dut.o_coissue_ctr_o == 1, "D2.1 co-issue telemetry counter incremented");

  // T2.2: Contention QoS tests (4 Host vs 4 Guest on 4-wide shared backend)
  arb.dut.host_lane_mask_i = 0xF;
  arb.dut.guest_lane_mask_i = 0xF;

  // 2.2a: QOS_RR strict alternation
  arb.dut.qos_mode_i = QOS_RR;
  int h_rr = 0, g_rr = 0;
  for (int i = 0; i < 8; ++i) {
    arb.dut.eval();
    Check(!(arb.dut.grant_host_o && arb.dut.grant_guest_o), "D2.2a 4+4 contention serializes cleanly");
    h_rr += arb.dut.grant_host_o;
    g_rr += arb.dut.grant_guest_o;
    arb.Tick();
  }
  Check(h_rr == 4 && g_rr == 4, "D2.2a QOS_RR exact 4:4 fairness");

  // 2.2b: QOS_HOST_PRIO bounded anti-starvation + 0-cycle VM-Exit preemption
  arb.Reset();
  arb.dut.qos_mode_i = QOS_HOST_PRIO;
  arb.dut.max_wait_i = 4;
  arb.dut.host_valid_i = 1; arb.dut.host_lane_mask_i = 0xF;
  arb.dut.guest_valid_i = 1; arb.dut.guest_lane_mask_i = 0xF;
  int h_hp = 0, g_hp = 0;
  for (int i = 0; i < 10; ++i) {
    arb.dut.eval();
    h_hp += arb.dut.grant_host_o;
    g_hp += arb.dut.grant_guest_o;
    arb.Tick();
  }
  Check(h_hp == 8 && g_hp == 2, "D2.2b QOS_HOST_PRIO favors Host 4:1 while never starving Guest");

  // Now drive Guest wait to 4 (so Guest would normally get anti-starvation slot),
  // assert host_vmexit_urgent_i=1 -> Host MUST preempt in 0 cycles!
  for (int i = 0; i < 4; ++i) arb.Tick(); // guest_wait_q == 4
  arb.dut.host_vmexit_urgent_i = 1;
  arb.dut.eval();
  Check(arb.dut.grant_host_o == 1 && arb.dut.grant_guest_o == 0,
        "D2.2b 0-cycle VM-Exit readiness preempts immediately");
  arb.Tick();
  Check(arb.dut.o_vmexit_preempt_ctr_o >= 1, "D2.2b vmexit_preempt_ctr incremented");
  arb.dut.host_vmexit_urgent_i = 0;

  // 2.2c: QOS_WEIGHTED (3:1) — ARCH-P1-03: verify immediate post-reset initial quota (H,H,H,G)!
  arb.Reset();
  arb.dut.qos_mode_i = QOS_WEIGHTED;
  arb.dut.host_weight_i = 3; arb.dut.guest_weight_i = 1; arb.dut.max_wait_i = 4;
  arb.dut.host_valid_i = 1; arb.dut.host_lane_mask_i = 0xF;
  arb.dut.guest_valid_i = 1; arb.dut.guest_lane_mask_i = 0xF;
  int h_w = 0, g_w = 0, h_first3 = 0, g_cyc3 = 0;
  for (int i = 0; i < 8; ++i) {
    arb.dut.eval();
    if (i < 3) h_first3 += arb.dut.grant_host_o;
    if (i == 3) g_cyc3 = arb.dut.grant_guest_o;
    h_w += arb.dut.grant_host_o;
    g_w += arb.dut.grant_guest_o;
    arb.Tick();
  }
  Check(h_first3 == 3 && g_cyc3 == 1,
        "D2.2c ARCH-P1-03 QOS_WEIGHTED loads initial quota=eff_host_w_c (3 immediate Host grants, then Guest)");
  Check(h_w == 6 && g_w == 2, "D2.2c QOS_WEIGHTED exact 3:1 grant ratio");

  // 2.2e: ARCH-P1-03 Zero combinational valid -> ready loop in shared-pack mode!
  arb.Reset();
  arb.dut.dual_backend_en_i = 0;
  arb.dut.qos_mode_i = QOS_RR;
  arb.dut.out_ready_i = 1;
  for (int fit_mode = 0; fit_mode < 2; ++fit_mode) {
    arb.dut.host_lane_mask_i  = fit_mode ? 0b0011 : 0xF;
    arb.dut.guest_lane_mask_i = fit_mode ? 0b0011 : 0xF;
    // Host ready_o MUST NOT depend on host_valid_i (for both guest_valid_i = 0 and 1)!
    for (int gv = 0; gv <= 1; ++gv) {
      arb.dut.guest_valid_i = gv;
      arb.dut.host_valid_i = 0; arb.dut.eval(); uint8_t hr0 = arb.dut.host_ready_o;
      arb.dut.host_valid_i = 1; arb.dut.eval(); uint8_t hr1 = arb.dut.host_ready_o;
      Check(hr0 == hr1, "D2.2e ARCH-P1-03 host_ready_o has zero comb dependency on host_valid_i");
    }
    // Guest ready_o MUST NOT depend on guest_valid_i (for both host_valid_i = 0 and 1)!
    for (int hv = 0; hv <= 1; ++hv) {
      arb.dut.host_valid_i = hv;
      arb.dut.guest_valid_i = 0; arb.dut.eval(); uint8_t gr0 = arb.dut.guest_ready_o;
      arb.dut.guest_valid_i = 1; arb.dut.eval(); uint8_t gr1 = arb.dut.guest_ready_o;
      Check(gr0 == gr1, "D2.2e ARCH-P1-03 guest_ready_o has zero comb dependency on guest_valid_i");
    }
  }

  // 2.2d: QOS_PRESSURE favors lower backend occupancy
  arb.Reset();
  arb.dut.qos_mode_i = QOS_PRESSURE;
  arb.dut.max_wait_i = 3;
  arb.dut.host_valid_i = 1; arb.dut.host_lane_mask_i = 0xF; arb.dut.host_occ_i = 60;
  arb.dut.guest_valid_i = 1; arb.dut.guest_lane_mask_i = 0xF; arb.dut.guest_occ_i = 4;
  arb.dut.eval();
  Check(arb.dut.grant_guest_o == 1 && arb.dut.grant_host_o == 0,
        "D2.2d QOS_PRESSURE prioritizes lower-occupancy Guest");
  arb.dut.host_occ_i = 4; arb.dut.guest_occ_i = 60;
  arb.dut.eval();
  Check(arb.dut.grant_host_o == 1 && arb.dut.grant_guest_o == 0,
        "D2.2d QOS_PRESSURE prioritizes lower-occupancy Host");

  // T2.3: Non-blocking Cross-Hart SMC coh_inv wired LIVE to Chimera v2.5 FE UOC
  FeHarness guest_fe;
  guest_fe.Reset();
  guest_fe.ActivateGuestPack(1, 0xD25C0001u, false);
  guest_fe.dut.uoc_rf_valid_i = 1;
  guest_fe.dut.uoc_rf_pc_i = 0x80004000ULL;
  guest_fe.dut.uoc_rf_uop_valid_i = 0xF;
  guest_fe.Tick();
  guest_fe.ClearRefill();

  arb.Reset();
  arb.dut.dual_backend_en_i = 1;
  arb.dut.host_valid_i = 1; arb.dut.host_lane_mask_i = 0xF;
  arb.dut.guest_valid_i = 1; arb.dut.guest_lane_mask_i = 0xF;
  arb.dut.guest_from_uoc_i = 1;

  // Before Host store: Guest UOC hits and both co-issue!
  guest_fe.dut.uoc_lk_valid_i = 1;
  guest_fe.dut.uoc_lk_pc_i = 0x80004000ULL;
  guest_fe.dut.coh_inv_valid_i = arb.dut.guest_coh_inv_valid_o;
  guest_fe.dut.fence_i_i = arb.dut.guest_fence_i_o;
  guest_fe.dut.eval();
  arb.dut.eval();
  Check(guest_fe.dut.uoc_hit_o == 1, "D2.3 Guest UOC warm hit before cross-hart SMC");
  Check(arb.dut.coissue_same_cyc_o == 1, "D2.3 dual-backend full 4W+4W simultaneous co-issue");

  // Host store triggers 0-cycle cross-hart SMC invalidation without stalling Host!
  arb.dut.host_store_valid_i = 1;
  arb.dut.host_store_addr_i = 0x80004000ULL;
  arb.dut.eval();
  guest_fe.dut.coh_inv_valid_i = arb.dut.guest_coh_inv_valid_o;
  guest_fe.dut.coh_inv_addr_i  = arb.dut.guest_coh_inv_addr_o;
  guest_fe.dut.fence_i_i       = arb.dut.guest_fence_i_o;
  guest_fe.dut.eval();
  Check(arb.dut.host_ready_o == 1, "D2.3 cross-hart SMC is non-blocking for Host");
  Check(arb.dut.guest_coh_inv_valid_o == 1 && arb.dut.guest_coh_inv_addr_o == 0x80004000ULL,
        "D2.3 0-cycle SMC coh_inv propagation");
  Check(guest_fe.dut.uoc_hit_o == 0, "D2.3 same-cycle stale Guest UOC hit blocked");
  Check(arb.dut.grant_guest_o == 0, "D2.3 stale UOC-sourced Guest co-issue suppressed during SMC");
  arb.Tick(); guest_fe.Tick();

  // Next cycle: Host store done, UOC valid bits are cleared -> still misses!
  arb.dut.host_store_valid_i = 0;
  arb.dut.eval();
  guest_fe.dut.coh_inv_valid_i = arb.dut.guest_coh_inv_valid_o;
  guest_fe.dut.fence_i_i       = arb.dut.guest_fence_i_o;
  guest_fe.dut.eval();
  Check(guest_fe.dut.uoc_hit_o == 0, "D2.3 next-cycle stale Guest UOC hit permanently invalidated");

  // Backpressured SMC FIFO overflow -> fail-closed global fence escalation, Host NEVER stalled!
  arb.dut.guest_uoc_inv_ready_i = 0;
  for (int i = 0; i < 6; ++i) {
    arb.dut.host_store_valid_i = 1;
    arb.dut.host_store_addr_i = 0x80005000ULL + uint64_t(i) * 64ULL;
    arb.dut.eval();
    Check(arb.dut.host_ready_o == 1, "D2.3 Host remains non-blocking under SMC FIFO backpressure");
    arb.Tick();
  }
  arb.dut.host_store_valid_i = 0;
  arb.dut.eval();
  Check(arb.dut.smc_fifo_full_o == 1 && arb.dut.guest_fence_i_o == 1 &&
        arb.dut.guest_coh_inv_valid_o == 0,
        "D2.3 ARCH-P1-03 SMC FIFO overflow escalates to guest_fence_i_o with coh_inv strictly suppressed");
  arb.dut.guest_uoc_inv_ready_i = 1;
  for (int i = 0; i < 6; ++i) arb.Tick();
  Check(arb.dut.smc_inv_pending_o == 0 && arb.dut.guest_fence_i_o == 0,
        "D2.3 backpressured SMC FIFO drains cleanly");
}

// =============================================================================
// SUITE D3 (Standalone FE + Bridge Virtualization, amocas.q & CFI Checks)
// =============================================================================
void RunSuiteD3Bridge() {
  FeHarness fe;
  Vbr br;
  br.eval(); // Run Verilator _eval_initial() before driving defaulted top-level ports
  fe.Reset();
  fe.ActivateGuestPack(1, 0xD30019B0u, false);

  // Refill 4-uop guest superblock:
  //   lane 0: UOP_ALU (rd=1)
  //   lane 1: UOP_ALU (rd=2)
  //   lane 2: UOP_SYSTEM (op=7) -> masked by sys_intercept_mask_i!
  //   lane 3: UOP_STORE (dangerous younger store -> MUST BE SQUASHED!)
  fe.dut.uoc_rf_valid_i = 1;
  fe.dut.uoc_rf_pc_i = 0x80006000ULL;
  fe.dut.uoc_rf_uop_valid_i = 0xF;
  SetBits(fe.dut.uoc_rf_uop_cls_i, 0, 3, UOP_ALU);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 3, 3, UOP_ALU);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 6, 3, UOP_SYSTEM);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 9, 3, UOP_STORE);
  SetBits(fe.dut.uoc_rf_uop_rd_i,  0, 6, 1);
  SetBits(fe.dut.uoc_rf_uop_rd_i,  6, 6, 2);
  SetBits(fe.dut.uoc_rf_uop_op_i, 12, 6, 7); // UOP_SYSTEM op[4:0] = 7
  SetBits(fe.dut.uoc_rf_uop_use_imm_i, 0, 4, 0b0011);
  SetBits(fe.dut.uoc_rf_uop_imm_i,  0, 64, 11);
  SetBits(fe.dut.uoc_rf_uop_imm_i, 64, 64, 22);
  fe.Tick();
  fe.ClearRefill();

  // Lookup WITH sys_intercept_mask_i = (1 << 7):
  // ARCH-P0-09: Masked UOP_SYSTEM on lane k>0 MUST force UOC miss fallback to cold path
  // so every intercepted UOP_SYSTEM carries its exact lane-k PC in sepc/mepc!
  fe.dut.uoc_lk_valid_i = 1;
  fe.dut.uoc_lk_pc_i = 0x80006000ULL;
  fe.dut.sys_intercept_mask_i = (1u << 7);
  fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 0 && fe.dut.sys_intercept_hit_o == 0,
        "D3.1 ARCH-P0-09 lane-2 masked UOP_SYSTEM forces UOC miss fallback for exact lane-k PC");

  // Dynamically clear sys_intercept_mask_i (WITHOUT flushing UOC!) -> warm hit restored!
  fe.dut.sys_intercept_mask_i = 0;
  fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 1 && fe.dut.sys_intercept_hit_o == 0 && fe.dut.emit_valid_o == 0xF,
        "D3.1 clearing sys_intercept_mask_i immediately unmasks warm UOC hit");

  // Lane k==0 masked UOP_SYSTEM stays warm UOC hit with exact PC and squashes younger lane 1!
  fe.dut.uoc_lk_valid_i = 0;
  fe.dut.uoc_rf_valid_i = 1;
  fe.dut.uoc_rf_pc_i = 0x80006100ULL;
  fe.dut.uoc_rf_uop_valid_i = 0b0011;
  SetBits(fe.dut.uoc_rf_uop_cls_i, 0, 3, UOP_SYSTEM);
  SetBits(fe.dut.uoc_rf_uop_cls_i, 3, 3, UOP_STORE);
  SetBits(fe.dut.uoc_rf_uop_op_i,  0, 6, 7);
  fe.Tick();
  fe.ClearRefill();
  fe.dut.uoc_lk_valid_i = 1;
  fe.dut.uoc_lk_pc_i = 0x80006100ULL;
  fe.dut.sys_intercept_mask_i = (1u << 7);
  fe.dut.eval();
  Check(fe.dut.uoc_hit_o == 1 && fe.dut.sys_intercept_hit_o == 1 &&
        fe.dut.emit_sys_intercept_o == 0b0001 && fe.dut.emit_valid_o == 0b0001 &&
        (fe.dut.emit_store_auth_o & 0b0010) == 0,
        "D3.1 lane-0 warm UOC hit intercepts with exact PC and revokes younger lane 1 store_auth");
  fe.dut.uoc_lk_valid_i = 0;
  fe.dut.sys_intercept_mask_i = 0;

  // Feed 4-uop cold-path bundle with distinct per-lane PCs into live mosaic_chimera_uop_bridge
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.sys_intercept_mask_i = (1u << 7);
  br.emit_valid_i = 0xF;
  SetBits(br.emit_class_i, 0, 3, UOP_ALU);
  SetBits(br.emit_class_i, 3, 3, UOP_ALU);
  SetBits(br.emit_class_i, 6, 3, UOP_SYSTEM);
  SetBits(br.emit_class_i, 9, 3, UOP_STORE);
  SetBits(br.emit_rd_i, 0, 6, 1);
  SetBits(br.emit_rd_i, 6, 6, 2);
  SetBits(br.emit_op_i, 12, 6, 7);
  SetBits(br.emit_use_imm_i, 0, 4, 0b0011);
  SetBits(br.emit_pc_i,   0, 64, 0x80006000ULL);
  SetBits(br.emit_pc_i,  64, 64, 0x80006004ULL);
  SetBits(br.emit_pc_i, 128, 64, 0x80006008ULL);
  SetBits(br.emit_pc_i, 192, 64, 0x8000600CULL);
  br.eval();
  Check(br.inj_valid_o == 1 && br.inj_count_o == 3, "D3.1 Bridge emits exact count=3 (0..1 + lane 2 trap)");
  Check(br.inj_sys_intercept_o == 0b0100, "D3.1 Bridge flags slot 2 sys_intercept");
  Check(GetBits(br.inj_pc_o, 128, 64) == 0x80006008ULL,
        "D3.1 ARCH-P0-09 Bridge preserves exact lane-2 PC (0x80006008) on intercepted UOP_SYSTEM");
  Check(GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbValid, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbUsesAlu, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.1 slot 0 older ALU preserved intact");
  Check(GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbValid, 1) == 1 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbUsesAlu, 1) == 1 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.1 slot 1 older ALU preserved intact");
  Check(GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbValid, 1) == 1 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbIsSystem, 1) == 1 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbFetchFault, 1) == 1 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbFaultCause, 5) == 22,
        "D3.1 slot 2 converted in-place to EXC_VIRTUAL_INSN (cause=22)");
  Check(GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbValid, 1) == 0,
        "D3.1 slot 3 younger store strictly squashed");

  // ARCH-P0-09(c): op[5]==1 (op=39) MUST NOT alias sys_intercept_mask_i bit 7!
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.sys_intercept_mask_i = (1u << 7);
  br.emit_valid_i = 0x1;
  SetBits(br.emit_class_i, 0, 3, UOP_SYSTEM);
  SetBits(br.emit_op_i, 0, 6, 39); // op[5]=1, op[4:0]=7
  br.eval();
  Check(br.inj_sys_intercept_o == 0 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.1 ARCH-P0-09(c) op=39 (op[5]=1) does NOT alias sys_intercept_mask_i[7]");

  // T3.2: ARCH-P0-03 strict mem_size=3'd4 guard:
  //   - Aligned amocas.q (is_amo=1, op=9, even rd & rs2) preserves mem_size=4
  //   - Regular UOP_STORE, regular UOP_LOAD, and non-CAS AMO clamp <= 3 (no cbo.inval alias!)
  //   - Odd-register amocas.q traps CAUSE_ILLEGAL_INSN (cause=2)!
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.emit_valid_i = 0b1111;
  SetBits(br.emit_class_i, 0, 3, UOP_LOAD);  // lane 0: aligned amocas.q (rd=10, rs2=12)
  SetBits(br.emit_class_i, 3, 3, UOP_STORE); // lane 1: regular store msz=4 -> clamp 3!
  SetBits(br.emit_class_i, 6, 3, UOP_LOAD);  // lane 2: regular load msz=4 -> clamp 3!
  SetBits(br.emit_class_i, 9, 3, UOP_LOAD);  // lane 3: non-CAS AMO (AMO_ADD) msz=4 -> clamp 3!
  SetBits(br.emit_is_amo_i, 0, 4, 0b1001);
  SetBits(br.emit_amo_aq_i, 0, 1, 1);
  SetBits(br.emit_amo_rl_i, 0, 1, 1);
  SetBits(br.emit_op_i,  0, 6, 9); // lane 0: AMO_OP_CAS
  SetBits(br.emit_op_i, 18, 6, 0); // lane 3: AMO_ADD
  SetBits(br.emit_mem_size_i, 0, 3, 4);
  SetBits(br.emit_mem_size_i, 3, 3, 4);
  SetBits(br.emit_mem_size_i, 6, 3, 4);
  SetBits(br.emit_mem_size_i, 9, 3, 4);
  SetBits(br.emit_rd_i,  0, 6, 10); // even rd
  SetBits(br.emit_rs1_i, 0, 6, 11);
  SetBits(br.emit_rs2_i, 0, 6, 12); // even rs2
  br.eval();
  Check(br.inj_valid_o == 1 && br.inj_count_o == 4, "D3.2 ARCH-P0-03 4-lane mem_size=4 guard emitted");
  Check(GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbMemKind, 3) == 3 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbMemSize, 3) == 4 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbAmoOp, 4) == 9 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbAmoAq, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbAmoRl, 1) == 1,
        "D3.2 aligned amocas.q preserves mem_size=4, MEM_AMO, AMO_OP_CAS, aq/rl");
  Check(GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbMemKind, 3) == 2 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbMemSize, 3) == 3,
        "D3.2 ARCH-P0-03 regular UOP_STORE clamps mem_size=4 -> 3 (never aliases cbo.inval)");
  Check(GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbMemKind, 3) == 1 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbMemSize, 3) == 3,
        "D3.2 ARCH-P0-03 regular UOP_LOAD clamps mem_size=4 -> 3 (never aliases cbo.inval)");
  Check(GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbMemKind, 3) == 3 &&
        GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbMemSize, 3) == 3,
        "D3.2 ARCH-P0-03 non-CAS AMO clamps mem_size=4 -> 3");

  // Odd-register amocas.q MUST fail-closed to CAUSE_ILLEGAL_INSN (cause=2)!
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.emit_valid_i = 0x1;
  SetBits(br.emit_class_i, 0, 3, UOP_LOAD);
  SetBits(br.emit_is_amo_i, 0, 1, 1);
  SetBits(br.emit_op_i, 0, 6, 9);
  SetBits(br.emit_mem_size_i, 0, 3, 4);
  SetBits(br.emit_rd_i, 0, 6, 11); // odd rd!
  SetBits(br.emit_rs2_i, 0, 6, 12);
  br.eval();
  Check(GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbIsSystem, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFaultCause, 5) == 2,
        "D3.2 ARCH-P0-03 odd-register amocas.q fails closed to CAUSE_ILLEGAL_INSN (2)");

  // T3.3: Generic CFI Trap Bridge (CAUSE_SW_CHECK=18) & Pointer-Tag Metadata Passthrough
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.cfi_trap_en_i = 1;
  br.emit_valid_i = 0b0111;
  SetBits(br.emit_class_i, 0, 3, UOP_ALU);
  SetBits(br.emit_class_i, 3, 3, UOP_SYSTEM);
  SetBits(br.emit_class_i, 6, 3, UOP_STORE);
  SetBits(br.emit_op_i, 3 * 2, 6, 18); // SYS_OP_CFI_LPAD at lane 1
  SetBits(br.emit_rd_i, 0, 6, 3);
  SetBits(br.emit_pc_i, 64, 64, 0x80007004ULL);
  br.eval();
  Check(br.inj_count_o == 2, "D3.3 CFI LPAD fault preserves lane 0 and squashes lane 2");
  Check(br.inj_cfi_trap_o == 0b0010 && GetBits(br.inj_cfi_kind_o, 2, 2) == 1,
        "D3.3 CFI LPAD kind=1 flagged on slot 1");
  Check(GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFetchFault, 1) == 1 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFaultCause, 5) == 18,
        "D3.3 CFI LPAD delivers CAUSE_SW_CHECK=18");

  // Shadow-stack check failure (op=19)
  SetBits(br.emit_op_i, 6, 6, 19); // SYS_OP_CFI_SSPOP
  br.eval();
  Check(br.inj_cfi_trap_o == 0b0010 && GetBits(br.inj_cfi_kind_o, 2, 2) == 2 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFaultCause, 5) == 18,
        "D3.3 CFI SSPOPCHK kind=2 delivers CAUSE_SW_CHECK=18");

  // Pointer-tag / masking metadata passthrough compacted over non-contiguous lanes (lanes 1 & 3)
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.ptr_mask_en_i = 1;
  br.ptr_pmm_i = 2; // PMLEN=7
  br.emit_valid_i = 0b1010;
  SetBits(br.emit_class_i, 3, 3, UOP_LOAD);
  SetBits(br.emit_class_i, 9, 3, UOP_STORE);
  SetBits(br.emit_tag_meta_i, 8, 8, 0x5Au);
  SetBits(br.emit_tag_meta_i, 24, 8, 0xA5u);
  br.eval();
  Check(br.inj_count_o == 2 && br.inj_tag_valid_o == 0b0011,
        "D3.3 pointer-tag valid compacted to slots 0..1");
  Check(GetBits(br.inj_tag_pmm_o, 0, 2) == 2 && GetBits(br.inj_tag_pmm_o, 2, 2) == 2,
        "D3.3 Smnpm/Ssnpm PMM=2 passed through per compacted lane");
  Check(GetBits(br.inj_tag_meta_o, 0, 8) == 0x5Au && GetBits(br.inj_tag_meta_o, 8, 8) == 0xA5u,
        "D3.3 TAG_META 0x5A/0xA5 preserved cleanly per compacted lane");

  // T3.4: ARCH-P0-09(a)+(b) UOP_FP / UOP_VEC Decode Mapping, Fail-Closed Unmapped, & Trap Priority
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.emit_valid_i = 0b1111;
  SetBits(br.emit_class_i, 0, 3, UOP_FP);  // lane 0: FP_ADD single RNE
  SetBits(br.emit_class_i, 3, 3, UOP_FP);  // lane 1: FP_MADD double DYN
  SetBits(br.emit_class_i, 6, 3, UOP_VEC); // lane 2: vadd.vv (op=1, vd=4)
  SetBits(br.emit_class_i, 9, 3, UOP_VEC); // lane 3: vle32.v (op=29, msz=2)
  SetBits(br.emit_op_i,  0, 6, 0);   // FP_ADD
  SetBits(br.emit_op_i,  6, 6, 34);  // FP_MADD
  SetBits(br.emit_op_i, 12, 6, 1);   // vadd.vv
  SetBits(br.emit_op_i, 18, 6, 29);  // vle*.v
  SetBits(br.emit_op_flag0_i, 0, 4, 0b0001); // lane 0 single (f0=1), lane 1 double (f0=0)
  SetBits(br.emit_aux_ctrl_i, 0, 3, 0);      // lane 0 RNE
  SetBits(br.emit_aux_ctrl_i, 3, 3, 7);      // lane 1 DYN
  SetBits(br.emit_rd_i, 12, 6, 4);           // lane 2 vd=4
  SetBits(br.emit_mem_size_i, 9, 3, 2);      // lane 3 msz=2 -> eew_sew=5 (32b)
  br.eval();
  Check(br.inj_count_o == 4, "D3.4 ARCH-P0-09 mapped UOP_FP + UOP_VEC emit all 4 lanes cleanly");
  Check(GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbIsFp, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFpOp, 6) == 0 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFpFmt, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFpDstFp, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFpModState, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.4 UOP_FP FP_ADD single maps cleanly to decode_ctl_t");
  Check(GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbIsFp, 1) == 1 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFpOp, 6) == 34 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFpFmt, 1) == 0 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFpRm, 3) == 7 &&
        GetBits(br.inj_ctl_o, 1 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.4 UOP_FP FP_MADD double DYN maps cleanly to decode_ctl_t");
  Check(GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbIsVec, 1) == 1 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbVecKind, 3) == 1 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbVecClass, 5) == 0 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbVecVd, 5) == 4 &&
        GetBits(br.inj_ctl_o, 2 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.4 UOP_VEC vadd.vv maps cleanly to decode_ctl_t");
  Check(GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbIsVec, 1) == 1 &&
        GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbVecKind, 3) == 2 &&
        GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbVecClass, 5) == 13 &&
        GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbVecEewSew, 3) == 5 &&
        GetBits(br.inj_ctl_o, 3 * kCtlBits + kCtlLsbFetchFault, 1) == 0,
        "D3.4 UOP_VEC vle32.v maps cleanly to decode_ctl_t");

  // Unmapped UOP_FP (op=40), reserved FP rm=5, and unmapped UOP_VEC (op=7) MUST fail-closed (NEVER silent NOP!)
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.emit_valid_i = 0b0011;
  SetBits(br.emit_class_i, 0, 3, UOP_FP);
  SetBits(br.emit_class_i, 3, 3, UOP_ALU);
  SetBits(br.emit_op_i, 0, 6, 40); // unmapped FP sub-op!
  br.eval();
  Check(br.inj_count_o == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbIsSystem, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFaultCause, 5) == 2,
        "D3.4 unmapped UOP_FP fails closed to CAUSE_ILLEGAL_INSN and squashes younger lanes");

  SetBits(br.emit_op_i, 0, 6, 0);     // FP_ADD
  SetBits(br.emit_aux_ctrl_i, 0, 3, 5); // reserved FP rounding mode!
  br.eval();
  Check(br.inj_count_o == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFaultCause, 5) == 2,
        "D3.4 reserved FP rm=5 fails closed to CAUSE_ILLEGAL_INSN");

  ClearBridge(br);
  br.chimera_active_i = 1;
  br.emit_valid_i = 0b0011;
  SetBits(br.emit_class_i, 0, 3, UOP_VEC);
  SetBits(br.emit_class_i, 3, 3, UOP_ALU);
  SetBits(br.emit_op_i, 0, 6, 7); // unmapped VEC sub-op!
  br.eval();
  Check(br.inj_count_o == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbIsSystem, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFetchFault, 1) == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFaultCause, 5) == 2,
        "D3.4 unmapped UOP_VEC fails closed to CAUSE_ILLEGAL_INSN and squashes younger lanes");

  // ARCH-P0-09(b): Trap priority (illegal trap NOT overwritten by concurrent cfi_trap_valid_i;
  //                solo cfi_trap_valid_i with trap_pc_i==0 gets oldest valid lane PC!)
  ClearBridge(br);
  br.chimera_active_i = 1;
  br.trap_valid_i = 1; br.oob_trap_i = 0; br.cfi_trap_valid_i = 1; br.cfi_trap_kind_i = 1;
  br.trap_pc_i = 0x80009000ULL;
  br.eval();
  Check(br.inj_count_o == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFaultCause, 5) == 2 &&
        GetBits(br.inj_pc_o, 0, 64) == 0x80009000ULL && br.inj_cfi_trap_o == 0,
        "D3.4 ARCH-P0-09(b) trap_valid_i && !oob_trap_i keeps CAUSE_ILLEGAL_INSN over cfi_trap_valid_i");

  ClearBridge(br);
  br.chimera_active_i = 1;
  br.trap_valid_i = 0; br.cfi_trap_valid_i = 1; br.cfi_trap_kind_i = 2;
  br.trap_pc_i = 0;
  br.emit_valid_i = 0b0110;
  SetBits(br.emit_pc_i, 64, 64, 0x80009104ULL);
  SetBits(br.emit_pc_i, 128, 64, 0x80009108ULL);
  br.eval();
  Check(br.inj_count_o == 1 &&
        GetBits(br.inj_ctl_o, 0 * kCtlBits + kCtlLsbFaultCause, 5) == 18 &&
        GetBits(br.inj_pc_o, 0, 64) == 0x80009104ULL && br.inj_cfi_trap_o == 1,
        "D3.4 ARCH-P0-09(b) solo cfi_trap_valid_i gets valid oldest-lane PC (0x80009104)");
}

// =============================================================================
// SUITE D2+D3 LIVE E2E: Vmosaic_smt_core (ENABLE_DUAL_FE_HOOK=1)
// Simultaneous Host-H0 (Native RV64) + Guest-H1 (Live Chimera v2.5 -> Bridge
// -> Dual-FE Arbiter -> H1 chimera_inj_*) + Cross-Hart SMC + Live ROB Traps!
// =============================================================================
struct SmtDualFeHarness {
  Vsmt smt;
  Vfe  guest_fe;
  Vbr  bridge;
  Varb arb;
  uint8_t ram[kRamSize];
  uint64_t h0_rf[32];
  uint64_t h1_rf[32];

  // 1-cycle registered IMEM/DMEM responses for H0 and H1
  bool h0_im_v = false, h0_dm_v = false, h1_dm_v = false;
  uint64_t h0_im_d = 0, h0_dm_d = 0, h1_dm_d = 0;
  uint8_t h0_im_id = 0, h0_im_ep = 0;

  int h0_commits = 0, h1_commits = 0, same_cyc_commits = 0;
  bool h0_smc_broadcast_seen = false;
  bool h1_saw_trap = false;
  uint64_t h1_trap_cause = 0;
  uint64_t h1_trap_pc = 0;

  SmtDualFeHarness() {
    std::memset(ram, 0, sizeof(ram));
    std::memset(h0_rf, 0, sizeof(h0_rf));
    std::memset(h1_rf, 0, sizeof(h1_rf));
  }

  void Write32(uint64_t addr, uint32_t v) {
    if (addr >= kRamBase && addr + 4 <= kRamBase + kRamSize) {
      std::memcpy(&ram[addr - kRamBase], &v, 4);
    }
  }
  uint64_t Read64(uint64_t addr) const {
    uint64_t v = 0;
    if (addr >= kRamBase && addr + 8 <= kRamBase + kRamSize) {
      std::memcpy(&v, &ram[addr - kRamBase], 8);
    }
    return v;
  }

  void ResetAll() {
    std::memset(h0_rf, 0, sizeof(h0_rf));
    std::memset(h1_rf, 0, sizeof(h1_rf));
    h0_im_v = h0_dm_v = h1_dm_v = false;
    h0_commits = h1_commits = same_cyc_commits = 0;
    h0_smc_broadcast_seen = false;
    h1_saw_trap = false; h1_trap_cause = 0; h1_trap_pc = 0;

    // Run Verilator _eval_initial() once before driving defaulted top-level ports
    smt.clk = 0; smt.rst = 1; smt.eval();
    guest_fe.clk_i = 0; guest_fe.rst_n_i = 0; guest_fe.eval();
    bridge.eval();
    arb.clk_i = 0; arb.rst_n_i = 0; arb.eval();

    // Reset SMT core (hold hart_en_i=0 until u_pers reaches PERS_SMT)
    smt.clk = 0; smt.rst = 1;
    smt.hart_en_i = 0b00;
    smt.fe_fast_fetch_en_i = 1; smt.fe_bpu_en_i = 1;
    smt.fab_dyn_i = 0; smt.cache_en_i = 0;
    smt.adaptive_enable_i = 0; smt.explicit_mode_i = 1; // PERS_SMT!
    smt.pmu_scalar_crit_i = 0; smt.pmu_smt_util_i = 128;
    smt.pmu_vec_density_i = 0; smt.pmu_cohort_match_i = 0;
    smt.h0_imem_req_ready_i = 1; smt.h0_dmem_req_ready_i = 1;
    smt.h1_imem_req_ready_i = 1; smt.h1_dmem_req_ready_i = 1;
    smt.h0_imem_rsp_valid_i = 0; smt.h0_imem_rsp_rdata_i = 0; smt.h0_imem_rsp_fault_i = 0;
    smt.h0_imem_rsp_id_i = 0; smt.h0_imem_rsp_epoch_i = 0; smt.h0_imem_rsp_len_i = 4;
    smt.h0_dmem_rsp_valid_i = 0; smt.h0_dmem_rsp_rdata_i = 0; smt.h0_dmem_rsp_fault_i = 0;
    smt.h0_ext_write_valid_i = 0; smt.h0_ext_write_addr_i = 0; smt.h0_ext_write_bytes_i = 0;
    smt.h1_imem_rsp_valid_i = 0; smt.h1_imem_rsp_rdata_i = 0; smt.h1_imem_rsp_fault_i = 0;
    smt.h1_imem_rsp_id_i = 0; smt.h1_imem_rsp_epoch_i = 0; smt.h1_imem_rsp_len_i = 4;
    smt.h1_dmem_rsp_valid_i = 0; smt.h1_dmem_rsp_rdata_i = 0; smt.h1_dmem_rsp_fault_i = 0;
    smt.h1_ext_write_valid_i = 0; smt.h1_ext_write_addr_i = 0; smt.h1_ext_write_bytes_i = 0;
    smt.b_h0_req_valid_i = 0; smt.b_h0_prefer_borrowed_i = 0; smt.b_h0_op_i = 0;
    smt.b_h0_rs1_i = 0; smt.b_h0_rs2_i = 0; smt.b_h0_rob_idx_i = 0; smt.b_h0_prd_i = 0; smt.b_h0_macro_tag_i = 0;
    smt.b_h1_req_valid_i = 0; smt.b_h1_op_i = 0; smt.b_h1_rs1_i = 0; smt.b_h1_rs2_i = 0;
    smt.b_h1_rob_idx_i = 0; smt.b_h1_prd_i = 0; smt.b_h1_macro_tag_i = 0;
    smt.coh_wb_snoop_en_i = 1; smt.unconv_mpp_en_i = 0; smt.pmu_auto_en_i = 0;
    smt.h0_lane_quota_req_ovr_i = 0; smt.h0_lane_quota_val_ovr_i = 0;
    smt.coh_xbar_en_i = 0; smt.sh_dmem_req_ready_i = 1; smt.sh_dmem_rsp_valid_i = 0;
    smt.sh_dmem_rsp_rdata_i = 0; smt.sh_dmem_rsp_fault_i = 0;
    smt.ext_dma_req_valid_i = 0; smt.ext_dma_req_addr_i = 0;
    smt.ext_dma_req_wdata_i = 0; smt.ext_dma_req_wstrb_i = 0;
    // H0 stays Native RVA23 (h0_chimera_inj_en_i=0), H1 uses Chimera injection (h1_chimera_inj_en_i=1)!
    smt.h0_chimera_inj_en_i = 0; smt.h0_chimera_inj_valid_i = 0; smt.h0_chimera_inj_count_i = 0;
    smt.h1_chimera_inj_en_i = 1; smt.h1_chimera_inj_valid_i = 0; smt.h1_chimera_inj_count_i = 0;

    // Reset Guest Chimera FE & Dual-FE Arbiter
    guest_fe.clk_i = 0; guest_fe.rst_n_i = 0;
    guest_fe.mode_key_i = 0; guest_fe.vmid_i = 5; guest_fe.hw_caps_i = kHwCapsFull;
    guest_fe.flush_i = 0; guest_fe.out_ready_i = 1;
    guest_fe.native_valid_i = 0;
    for (int i = 0; i < 8; ++i) guest_fe.native_pc_i[i] = 0;
    for (int i = 0; i < 4; ++i) guest_fe.native_insn_i[i] = 0;
    guest_fe.cfg_valid_i = 0; guest_fe.cfg_op_i = 0; guest_fe.cfg_idx_i = 0;
    guest_fe.cfg_subword_i = 0; guest_fe.cfg_data_i = 0;
    guest_fe.xcmd_valid_i = 0; guest_fe.xcmd_op_i = 0; guest_fe.xcmd_arg_i = 0;
    guest_fe.linmem_cfg_we_i = 0; guest_fe.linmem_cfg_en_i = 0;
    guest_fe.linmem_base_i = 0; guest_fe.linmem_limit_i = 0;
    guest_fe.fence_i_i = 0; guest_fe.coh_inv_valid_i = 0; guest_fe.coh_inv_addr_i = 0;
    guest_fe.ckpt_save_i = 0; guest_fe.ckpt_save_id_i = 0; guest_fe.arch_commit_i = 0;
    guest_fe.rollback_valid_i = 0; guest_fe.rollback_to_arch_i = 0; guest_fe.rollback_ckpt_id_i = 0;
    guest_fe.fetch_valid_i = 0; guest_fe.fetch_pc_i = 0; guest_fe.fetch_valid_bytes_i = 0;
    for (int i = 0; i < 4; ++i) guest_fe.fetch_bytes_i[i] = 0;
    guest_fe.fetch_asid_i = 2; guest_fe.fetch_phys_page_i = 0x80000; guest_fe.fetch_code_gen_i = 1;
    guest_fe.fetch_exec_perm_ok_i = 1; guest_fe.fetch_bundle_flush_i = 0; guest_fe.fetch_linmem_addr_i = 0;
    guest_fe.cstack_cmd_valid_i = 0; guest_fe.cstack_cmd_op_i = 0; guest_fe.cstack_cmd_depth_i = 0;
    guest_fe.cstack_cmd_cond_i = 0; guest_fe.cstack_cmd_taken_i = 0; guest_fe.cstack_cmd_arity_i = 0;
    guest_fe.cstack_cmd_cont_pc_i = 0; guest_fe.cstack_cmd_end_pc_i = 0;
    guest_fe.uoc_en_i = 1; guest_fe.uoc_lk_valid_i = 0; guest_fe.uoc_lk_pc_i = 0; guest_fe.uoc_lk_sp_i = 0;
    guest_fe.uoc_rf_valid_i = 0; guest_fe.uoc_rf_pc_i = 0; guest_fe.uoc_rf_uop_valid_i = 0;
    guest_fe.uoc_canon_rat_en_i = 0; guest_fe.uoc_lk_canon_rat_ok_i = 1; guest_fe.uoc_rf_canon_rat_i = 1;
    guest_fe.uoc_auto_rf_en_i = 0; guest_fe.addr_mem_fuse_en_i = 0;
    guest_fe.native_uoc_en_i = 0; guest_fe.sys_intercept_mask_i = 0;
    guest_fe.uoc_way_lock_mask_i = 0;
    guest_fe.nat_af_valid_i = 0; guest_fe.nat_af_pc_i = 0;
    guest_fe.nat_af_bytes_i = 16; guest_fe.nat_af_ops_i = 4;
    guest_fe.nat_af_uop_valid_i = 0; guest_fe.nat_af_uop_cls_i = 0;
    guest_fe.nat_af_uop_rd_i = 0; guest_fe.nat_af_uop_rs1_i = 0; guest_fe.nat_af_uop_rs2_i = 0;
    guest_fe.nat_af_uop_op_i = 0; guest_fe.nat_af_uop_msz_i = 0; guest_fe.nat_af_uop_aux_i = 0;
    guest_fe.nat_af_uop_use_imm_i = 0;
    for (int i = 0; i < 8; ++i) guest_fe.nat_af_uop_imm_i[i] = 0;
    guest_fe.call_push_i = 0; guest_fe.call_pop_i = 0; guest_fe.call_ret_pc_i = 0; guest_fe.call_caller_sp_i = 0;

    arb.clk_i = 0; arb.rst_n_i = 0;
    arb.qos_mode_i = QOS_HOST_PRIO; arb.coexec_en_i = 1; arb.dual_backend_en_i = 1;
    arb.host_weight_i = 2; arb.guest_weight_i = 2; arb.max_wait_i = 4;
    arb.vmexit_quiesce_guest_i = 0; arb.enforce_domain_sep_i = 1;
    arb.host_valid_i = 0; arb.host_lane_mask_i = 0;
    arb.host_hart_id_i = 0; arb.host_vmid_i = 0; arb.host_asid_i = 1;
    arb.guest_valid_i = 0; arb.guest_lane_mask_i = 0;
    arb.guest_hart_id_i = 1; arb.guest_vmid_i = 5; arb.guest_asid_i = 2;
    arb.guest_from_uoc_i = 0;
    arb.host_store_valid_i = 0; arb.host_store_addr_i = 0;
    arb.host_fence_i_i = 0; arb.guest_uoc_inv_ready_i = 1;
    arb.out_ready_i = 1; arb.h0_issue_ready_i = 1; arb.h1_issue_ready_i = 1;

    for (int i = 0; i < 8; ++i) StepCycle(false, 0, false, 0);
    smt.rst = 0; guest_fe.rst_n_i = 1; arb.rst_n_i = 1;
    // Wait for mosaic_personality_ctrl (MIN_RESIDENCE=16) to publish PERS_SMT (mode=1)
    for (int i = 0; i < 40 && !(smt.o_pers_active_mode_o == 1 && smt.o_pers_admit_enable_o == 1); ++i) {
      StepCycle(false, 0, false, 0);
    }
    // Keep H0 paused until Guest UOC is warmed so both harts start co-execution together!
    smt.hart_en_i = 0b10;
    StepCycle(false, 0, false, 0);
  }

  void StepCycle(bool inject_h1, uint32_t sys_mask, bool cfi_en, uint8_t cfi_fail) {
    // 1. Service H0 IMEM/DMEM and H1 DMEM responses
    smt.h0_imem_rsp_valid_i = h0_im_v ? 1 : 0;
    smt.h0_imem_rsp_rdata_i = h0_im_d;
    smt.h0_imem_rsp_id_i    = h0_im_id;
    smt.h0_imem_rsp_epoch_i = h0_im_ep;
    smt.h0_imem_rsp_len_i   = 4;
    smt.h0_dmem_rsp_valid_i = h0_dm_v ? 1 : 0;
    smt.h0_dmem_rsp_rdata_i = h0_dm_d;
    smt.h1_dmem_rsp_valid_i = h1_dm_v ? 1 : 0;
    smt.h1_dmem_rsp_rdata_i = h1_dm_d;
    smt.eval();

    // 2. Wire H0 cross-hart SMC broadcast -> Dual-FE Arbiter -> Guest Chimera FE!
    if (smt.o_h0_to_h1_smc_inv_valid_o) h0_smc_broadcast_seen = true;
    arb.host_store_valid_i = smt.o_h0_to_h1_smc_inv_valid_o;
    arb.host_store_addr_i  = smt.o_h0_to_h1_smc_inv_addr_o;
    arb.host_fence_i_i     = smt.o_h0_to_h1_smc_inv_all_o;
    arb.h0_issue_ready_i   = 1;
    arb.h1_issue_ready_i   = smt.o_h1_chimera_inj_ready_o;
    arb.eval();

    guest_fe.coh_inv_valid_i = arb.guest_coh_inv_valid_o;
    guest_fe.coh_inv_addr_i  = arb.guest_coh_inv_addr_o;
    guest_fe.fence_i_i       = arb.guest_fence_i_o;
    guest_fe.sys_intercept_mask_i = sys_mask;
    guest_fe.eval();

    // 3. Bridge Guest Chimera FE uops -> H1 injection port (gated by Dual-FE Arbiter!)
    if (inject_h1) {
      ConnectFeToBridge(guest_fe, bridge, true, sys_mask, cfi_en, cfi_fail);
      arb.host_valid_i = 1; arb.host_lane_mask_i = 0x3;
      arb.guest_valid_i = bridge.inj_valid_o;
      arb.guest_lane_mask_i = (bridge.inj_count_o >= 4) ? 0xF : ((1u << bridge.inj_count_o) - 1u);
      arb.guest_from_uoc_i = guest_fe.uoc_hit_o;
      arb.eval();

      smt.h1_chimera_inj_en_i    = 1;
      smt.h1_chimera_inj_valid_i = arb.h1_issue_valid_o && bridge.inj_valid_o;
      smt.h1_chimera_inj_count_i = bridge.inj_count_o;
      for (int i = 0; i < 8; ++i)  smt.h1_chimera_inj_pc_i[i]   = bridge.inj_pc_o[i];
      for (int i = 0; i < 49; ++i) smt.h1_chimera_inj_ctl_i[i]  = bridge.inj_ctl_o[i];
      smt.h1_chimera_inj_len_i   = bridge.inj_len_o;
      for (int i = 0; i < 4; ++i)  smt.h1_chimera_inj_bits_i[i] = bridge.inj_bits_o[i];
    } else {
      smt.h1_chimera_inj_valid_i = 0;
      smt.h1_chimera_inj_count_i = 0;
      arb.host_valid_i = 0; arb.guest_valid_i = 0;
    }
    smt.eval();

    // 4. Latch next-cycle memory requests BEFORE rising edge
    bool n_h0_im_v = false, n_h0_dm_v = false, n_h1_dm_v = false;
    uint64_t n_h0_im_d = 0, n_h0_dm_d = 0, n_h1_dm_d = 0;
    uint8_t n_h0_im_id = 0, n_h0_im_ep = 0;
    if (smt.h0_imem_req_valid_o) {
      n_h0_im_v = true;
      n_h0_im_id = smt.h0_imem_req_id_o;
      n_h0_im_ep = smt.h0_imem_req_epoch_o;
      n_h0_im_d  = Read64(smt.h0_imem_req_addr_o);
    }
    if (smt.h0_dmem_req_valid_o) {
      n_h0_dm_v = true;
      uint64_t a = smt.h0_dmem_req_addr_o;
      if (smt.h0_dmem_req_we_o) {
        if (a >= kRamBase && a + 8 <= kRamBase + kRamSize) {
          uint64_t wd = smt.h0_dmem_req_wdata_o;
          std::memcpy(&ram[a - kRamBase], &wd, 8);
        }
      } else {
        n_h0_dm_d = Read64(a);
      }
    }
    if (smt.h1_dmem_req_valid_o) {
      n_h1_dm_v = true;
      n_h1_dm_d = Read64(smt.h1_dmem_req_addr_o);
    }
    h0_im_v = n_h0_im_v; h0_im_d = n_h0_im_d; h0_im_id = n_h0_im_id; h0_im_ep = n_h0_im_ep;
    h0_dm_v = n_h0_dm_v; h0_dm_d = n_h0_dm_d;
    h1_dm_v = n_h1_dm_v; h1_dm_d = n_h1_dm_d;

    // 5. Clock edge for all three synchronized domains
    smt.clk = 1; guest_fe.clk_i = 1; arb.clk_i = 1;
    smt.eval(); guest_fe.eval(); arb.eval();

    // 6. Sample architectural retire events on BOTH Hart 0 & Hart 1!
    uint32_t v0 = smt.o_h0_ev_valid_o;
    uint32_t v1 = smt.o_h1_ev_valid_o;
    if (v0 && v1) ++same_cyc_commits;
    for (int lane = 0; lane < 4; ++lane) {
      if ((v0 >> lane) & 1u) {
        ++h0_commits;
        if ((smt.o_h0_ev_reg_we_o >> lane) & 1u) {
          uint32_t rd = (smt.o_h0_ev_rd_o >> (lane * 5)) & 0x1Fu;
          uint64_t val = GetBits(smt.o_h0_ev_value_o, uint32_t(lane * 64), 64);
          if (rd != 0) h0_rf[rd] = val;
        }
      }
      if ((v1 >> lane) & 1u) {
        ++h1_commits;
        if ((smt.o_h1_ev_reg_we_o >> lane) & 1u) {
          uint32_t rd = (smt.o_h1_ev_rd_o >> (lane * 5)) & 0x1Fu;
          uint64_t val = GetBits(smt.o_h1_ev_value_o, uint32_t(lane * 64), 64);
          if (rd != 0) h1_rf[rd] = val;
        }
        if ((smt.o_h1_ev_trap_o >> lane) & 1u) {
          h1_saw_trap = true;
          h1_trap_cause = GetBits(smt.o_h1_ev_trap_cause_o, uint32_t(lane * 64), 64);
          h1_trap_pc    = GetBits(smt.o_h1_ev_pc_o, uint32_t(lane * 64), 64);
        }
      }
    }

    smt.clk = 0; guest_fe.clk_i = 0; arb.clk_i = 0;
    smt.eval(); guest_fe.eval(); arb.eval();
  }

  void ActivateGuestOnH1() {
    auto xcmd = [&](uint8_t op) {
      guest_fe.xcmd_valid_i = 1; guest_fe.xcmd_op_i = op;
      StepCycle(false, 0, false, 0);
      guest_fe.xcmd_valid_i = 0;
    };
    auto cfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
      guest_fe.cfg_valid_i = 1; guest_fe.cfg_op_i = op; guest_fe.cfg_idx_i = idx;
      guest_fe.cfg_subword_i = sw; guest_fe.cfg_data_i = d;
      StepCycle(false, 0, false, 0);
      guest_fe.cfg_valid_i = 0;
    };
    guest_fe.mode_key_i = 1;
    xcmd(1);
    cfg(3, 0, 0, (0x511719B0ULL << 32) | 0x511719B0ULL);
    cfg(3, 0, 1, 0x43484D34ULL);
    cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
    cfg(3, 0, 3, (1ULL << 3));
    xcmd(2);
    xcmd(3);
    for (int i = 0; i < 16 && guest_fe.pack_state_o != 3; ++i) StepCycle(false, 0, false, 0);
    xcmd(4);
  }
};

void RunSuiteSmtLiveCoexec() {
  SmtDualFeHarness h;

  // Load Native RVA23 Host program at 0x80000000 for Hart 0:
  //   x1 = 100; x2 = 23; x3 = x1 + x2 (= 123);
  //   x4 = pc + 0x10000 - 12 = 0x80010000; sd x3, 0(x4) -> triggers live o_h0_to_h1_smc_inv_valid_o!
  //   loop: addi x5, x5, 1; jal x0, loop
  uint64_t pc = kRamBase;
  h.Write32(pc, rv_addi(1, 0, 100)); pc += 4;
  h.Write32(pc, rv_addi(2, 0, 23));  pc += 4;
  h.Write32(pc, rv_add(3, 1, 2));    pc += 4;
  h.Write32(pc, rv_auipc(4, 0x10));  pc += 4; // pc=0x8000000c -> x4=0x8001000c
  h.Write32(pc, rv_addi(4, 4, -12)); pc += 4; // x4=0x80010000
  h.Write32(pc, rv_sd(3, 4, 0));     pc += 4;
  h.Write32(pc, rv_addi(5, 5, 1));   pc += 4;
  h.Write32(pc, rv_jal(0, -4));      pc += 4;

  h.ResetAll();
  Check(h.smt.o_pers_active_mode_o == 1, "D2.4 mosaic_smt_core entered PERS_SMT mode");
  Check(h.smt.o_h1_chimera_inj_ready_o == 1, "D2.4 ENABLE_DUAL_FE_HOOK exposes H1 chimera_inj_ready_o=1");
  h.ActivateGuestOnH1();

  // 1) Refill Guest-H1 Chimera UOC with a clean warm ALU block at 0x8000A100 (for live SMC invalidation test)
  //    AND a 4-uop block with lane-2 UOP_SYSTEM at 0x8000A000 (verifying ARCH-P0-09 UOC miss fallback!)
  h.guest_fe.uoc_rf_valid_i = 1;
  h.guest_fe.uoc_rf_pc_i = 0x8000A100ULL;
  h.guest_fe.uoc_rf_uop_valid_i = 0x1;
  SetBits(h.guest_fe.uoc_rf_uop_cls_i, 0, 3, UOP_ALU);
  SetBits(h.guest_fe.uoc_rf_uop_rd_i,  0, 6, 13);
  SetBits(h.guest_fe.uoc_rf_uop_use_imm_i, 0, 4, 0x1);
  SetBits(h.guest_fe.uoc_rf_uop_imm_i, 0, 64, 33);
  h.StepCycle(false, 0, false, 0);

  h.guest_fe.uoc_rf_valid_i = 1;
  h.guest_fe.uoc_rf_pc_i = 0x8000A000ULL;
  h.guest_fe.uoc_rf_uop_valid_i = 0xF;
  SetBits(h.guest_fe.uoc_rf_uop_cls_i, 0, 3, UOP_ALU);
  SetBits(h.guest_fe.uoc_rf_uop_cls_i, 3, 3, UOP_ALU);
  SetBits(h.guest_fe.uoc_rf_uop_cls_i, 6, 3, UOP_SYSTEM);
  SetBits(h.guest_fe.uoc_rf_uop_cls_i, 9, 3, UOP_ALU);
  SetBits(h.guest_fe.uoc_rf_uop_rd_i,  0, 6, 10);
  SetBits(h.guest_fe.uoc_rf_uop_rd_i,  6, 6, 11);
  SetBits(h.guest_fe.uoc_rf_uop_rd_i, 18, 6, 12);
  SetBits(h.guest_fe.uoc_rf_uop_op_i, 12, 6, 7);
  SetBits(h.guest_fe.uoc_rf_uop_use_imm_i, 0, 4, 0b1011);
  SetBits(h.guest_fe.uoc_rf_uop_imm_i,   0, 64, 55);
  SetBits(h.guest_fe.uoc_rf_uop_imm_i,  64, 64, 44);
  SetBits(h.guest_fe.uoc_rf_uop_imm_i, 192, 64, 999);
  h.StepCycle(false, 0, false, 0);
  h.guest_fe.uoc_rf_valid_i = 0;

  // Verify ARCH-P0-09: with sys_intercept_mask_i=(1<<7), lane-2 UOP_SYSTEM forces UOC miss on guest_fe!
  h.guest_fe.uoc_lk_valid_i = 1;
  h.guest_fe.uoc_lk_pc_i = 0x8000A000ULL;
  h.guest_fe.sys_intercept_mask_i = (1u << 7);
  h.guest_fe.eval();
  Check(h.guest_fe.uoc_hit_o == 0,
        "D3.1 ARCH-P0-09 SMT guest_fe forces UOC miss on lane-2 masked UOP_SYSTEM");
  h.guest_fe.sys_intercept_mask_i = 0;
  h.guest_fe.uoc_lk_valid_i = 0;

  // Release Host-H0 Native + Guest-H1 Chimera simultaneously!
  h.smt.hart_en_i = 0b11;

  // Inject ONE cold-path bundle with exact per-lane PCs (0x8000A000..0x8000A00C) through live Bridge -> Arbiter -> SMT H1
  // while Host-H0 runs Native RVA23 simultaneously!
  bool injected = false;
  for (int cyc = 0; cyc < 120; ++cyc) {
    if (!injected && h.smt.o_h1_chimera_inj_ready_o) {
      // Check warm UOC hit on 0x8000A100 before Host-H0's store arrives
      h.guest_fe.uoc_lk_valid_i = 1;
      h.guest_fe.uoc_lk_pc_i = 0x8000A100ULL;
      h.guest_fe.eval();
      Check(h.guest_fe.uoc_hit_o == 1, "D2.4 Guest-H1 warm UOC entry valid before Host-H0 store");
      h.guest_fe.uoc_lk_valid_i = 0;

      // Drive Bridge directly with exact per-lane cold-path PCs (lane 2 @ 0x8000A008 masked UOP_SYSTEM op=7)
      ClearBridge(h.bridge);
      h.bridge.chimera_active_i     = 1;
      h.bridge.sys_intercept_mask_i = (1u << 7);
      h.bridge.emit_valid_i         = 0xF;
      SetBits(h.bridge.emit_class_i, 0, 3, UOP_ALU);
      SetBits(h.bridge.emit_class_i, 3, 3, UOP_ALU);
      SetBits(h.bridge.emit_class_i, 6, 3, UOP_SYSTEM);
      SetBits(h.bridge.emit_class_i, 9, 3, UOP_ALU);
      SetBits(h.bridge.emit_rd_i,  0, 6, 10);
      SetBits(h.bridge.emit_rd_i,  6, 6, 11);
      SetBits(h.bridge.emit_rd_i, 18, 6, 12);
      SetBits(h.bridge.emit_op_i, 12, 6, 7);
      SetBits(h.bridge.emit_use_imm_i, 0, 4, 0b1011);
      SetBits(h.bridge.emit_imm_i,   0, 64, 55);
      SetBits(h.bridge.emit_imm_i,  64, 64, 44);
      SetBits(h.bridge.emit_imm_i, 192, 64, 999);
      SetBits(h.bridge.emit_pc_i,   0, 64, 0x8000A000ULL);
      SetBits(h.bridge.emit_pc_i,  64, 64, 0x8000A004ULL);
      SetBits(h.bridge.emit_pc_i, 128, 64, 0x8000A008ULL);
      SetBits(h.bridge.emit_pc_i, 192, 64, 0x8000A00CULL);
      h.bridge.eval();

      h.arb.host_valid_i = 1; h.arb.host_lane_mask_i = 0x3;
      h.arb.guest_valid_i = h.bridge.inj_valid_o;
      h.arb.guest_lane_mask_i = (h.bridge.inj_count_o >= 4) ? 0xF : ((1u << h.bridge.inj_count_o) - 1u);
      h.arb.guest_from_uoc_i = 0;
      h.arb.h0_issue_ready_i = 1;
      h.arb.h1_issue_ready_i = h.smt.o_h1_chimera_inj_ready_o;
      h.arb.eval();

      h.smt.h1_chimera_inj_en_i    = 1;
      h.smt.h1_chimera_inj_valid_i = h.arb.h1_issue_valid_o && h.bridge.inj_valid_o;
      h.smt.h1_chimera_inj_count_i = h.bridge.inj_count_o;
      for (int i = 0; i < 8; ++i)  h.smt.h1_chimera_inj_pc_i[i]   = h.bridge.inj_pc_o[i];
      for (int i = 0; i < 49; ++i) h.smt.h1_chimera_inj_ctl_i[i]  = h.bridge.inj_ctl_o[i];
      h.smt.h1_chimera_inj_len_i   = h.bridge.inj_len_o;
      for (int i = 0; i < 4; ++i)  h.smt.h1_chimera_inj_bits_i[i] = h.bridge.inj_bits_o[i];
      h.smt.eval();
      // Latch next-cycle requests and clock edge manually for this one cold-injection cycle
      bool n_h0_im_v = false, n_h0_dm_v = false, n_h1_dm_v = false;
      uint64_t n_h0_im_d = 0, n_h0_dm_d = 0, n_h1_dm_d = 0;
      uint8_t n_h0_im_id = 0, n_h0_im_ep = 0;
      if (h.smt.h0_imem_req_valid_o) {
        n_h0_im_v = true; n_h0_im_id = h.smt.h0_imem_req_id_o;
        n_h0_im_ep = h.smt.h0_imem_req_epoch_o; n_h0_im_d = h.Read64(h.smt.h0_imem_req_addr_o);
      }
      h.h0_im_v = n_h0_im_v; h.h0_im_d = n_h0_im_d; h.h0_im_id = n_h0_im_id; h.h0_im_ep = n_h0_im_ep;
      h.h0_dm_v = n_h0_dm_v; h.h0_dm_d = n_h0_dm_d; h.h1_dm_v = n_h1_dm_v; h.h1_dm_d = n_h1_dm_d;
      h.smt.clk = 1; h.guest_fe.clk_i = 1; h.arb.clk_i = 1;
      h.smt.eval(); h.guest_fe.eval(); h.arb.eval();
      h.smt.clk = 0; h.guest_fe.clk_i = 0; h.arb.clk_i = 0;
      h.smt.eval(); h.guest_fe.eval(); h.arb.eval();
      injected = true;
    } else {
      h.StepCycle(false, 0, false, 0);
    }
    if (h.h1_saw_trap && h.h0_rf[3] == 123 && h.h0_smc_broadcast_seen) break;
  }

  Check(injected, "D2.4+D3.1 injected Guest Chimera bundle into SMT H1");
  Check(h.h0_commits > 0 && h.h1_commits > 0, "D2.4 BOTH Host-H0 (Native) and Guest-H1 (Chimera) retired uops");
  Check(h.h0_rf[3] == 123, "D2.4 Host-H0 Native RVA23 computed x3=123");
  Check(h.Read64(0x80010000ULL) == 123, "D2.4 Host-H0 Native store committed 123 to RAM");
  Check(h.h0_smc_broadcast_seen, "D2.4 Host-H0 store triggered live o_h0_to_h1_smc_inv_valid_o");
  Check(h.h1_rf[10] == 55 && h.h1_rf[11] == 44, "D3.1 LIVE SMT H1 retired older lanes 0..1 (x10=55, x11=44)");
  Check(h.h1_rf[12] == 0, "D3.1 LIVE SMT H1 strictly squashed younger lane 3 (x12==0)");
  Check(h.h1_saw_trap && h.h1_trap_cause == 22 && h.h1_trap_pc == 0x8000A008ULL,
        "D3.1 ARCH-P0-09 LIVE SMT H1 delivered ROB-head trap cause=22 with EXACT lane-2 PC 0x8000A008");

  // Verify H0's store invalidated Guest-H1's warm UOC entry (0x8000A100) via the live Dual-FE Arbiter bridge!
  h.guest_fe.uoc_lk_valid_i = 1;
  h.guest_fe.uoc_lk_pc_i = 0x8000A100ULL;
  h.guest_fe.eval();
  Check(h.guest_fe.uoc_hit_o == 0, "D2.4 Host-H0 live store invalidated Guest-H1 UOC via Dual-FE Arbiter");

  // Now verify live CFI CAUSE_SW_CHECK=18 delivery on SMT H1!
  SmtDualFeHarness h_cfi;
  pc = kRamBase;
  h_cfi.Write32(pc, rv_addi(1, 0, 77)); pc += 4;
  h_cfi.Write32(pc, rv_jal(0, 0));      pc += 4;
  h_cfi.ResetAll();
  h_cfi.ActivateGuestOnH1();
  h_cfi.guest_fe.uoc_rf_valid_i = 1;
  h_cfi.guest_fe.uoc_rf_pc_i = 0x8000B000ULL;
  h_cfi.guest_fe.uoc_rf_uop_valid_i = 0b0111;
  SetBits(h_cfi.guest_fe.uoc_rf_uop_cls_i, 0, 3, UOP_ALU);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_cls_i, 3, 3, UOP_SYSTEM);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_cls_i, 6, 3, UOP_ALU);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_rd_i, 0, 6, 15);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_rd_i, 12, 6, 16);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_op_i, 6, 6, 18); // SYS_OP_CFI_LPAD
  SetBits(h_cfi.guest_fe.uoc_rf_uop_use_imm_i, 0, 4, 0b0101);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_imm_i, 0, 64, 88);
  SetBits(h_cfi.guest_fe.uoc_rf_uop_imm_i, 128, 64, 777);
  h_cfi.StepCycle(false, 0, false, 0);
  h_cfi.guest_fe.uoc_rf_valid_i = 0;
  h_cfi.smt.hart_en_i = 0b11;

  bool inj_cfi = false;
  for (int cyc = 0; cyc < 100; ++cyc) {
    bool do_inj = false;
    if (!inj_cfi && h_cfi.smt.o_h1_chimera_inj_ready_o) {
      h_cfi.guest_fe.uoc_lk_valid_i = 1;
      h_cfi.guest_fe.uoc_lk_pc_i = 0x8000B000ULL;
      h_cfi.guest_fe.eval();
      if (h_cfi.guest_fe.uoc_hit_o) { do_inj = true; inj_cfi = true; }
    } else {
      h_cfi.guest_fe.uoc_lk_valid_i = 0;
    }
    h_cfi.StepCycle(do_inj, 0, true /*cfi_en*/, 0);
    if (h_cfi.h1_saw_trap && h_cfi.h0_rf[1] == 77) break;
  }
  Check(h_cfi.h0_rf[1] == 77, "D3.3 Host-H0 Native x1=77 co-executed during Guest CFI check");
  Check(h_cfi.h1_rf[15] == 88 && h_cfi.h1_rf[16] == 0,
        "D3.3 LIVE SMT H1 retired lane 0 (x15=88) and squashed younger lane 2 (x16==0)");
  Check(h_cfi.h1_saw_trap && h_cfi.h1_trap_cause == 18,
        "D3.3 LIVE SMT H1 delivered precise ROB-head CFI trap cause=18 (CAUSE_SW_CHECK)");
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  RunSuiteD1();
  RunSuiteD2ArbAndSmc();
  RunSuiteD3Bridge();
  RunSuiteSmtLiveCoexec();
  std::printf("[tb_dual_fe_coexec] checks=%d errors=%d %s\n",
              g_checks, g_errors, (g_errors == 0) ? "PASS" : "FAIL");
  return (g_errors == 0) ? 0 : 1;
}
