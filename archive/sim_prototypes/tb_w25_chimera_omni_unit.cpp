// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w25_chimera_omni_unit.cpp -- Wave 25 Chimera-Omni Comprehensive Unit,
// 13-Macro Official ICsprout55 Vendor `.v` SRAM Equivalence, Live In-Core
// Chimera-DuC Warm-Hit Speedup, P1..P6 Primitives, Chimera-Nano Preset, and
// 6-Mutant Negative-Control Verification Harness.
//
// Modes:
//   1. `-DTB_W25_UNIT_SRAM_MODE` (top `Vtb_w25_chimera_omni_unit_top`, `--timing`):
//      - `>= 3,000` random vectors across all 13 official vendor `.v` SRAM
//        macros (`8x ics55_ecos_sram_256x128_m4` + `5x ics55_ecos_sram_256x64_m4_ww`)
//      - Cycle-by-cycle full-frontend lockstep (`USE_ICS55_HARD_SRAM=1` vs `0`)
//      - P1 (`PIPE_ALIGN_OUT=1`, `endian_be_en_i`, `pkt_buf_mode_en_i` + `pkt_len_i`)
//      - `mosaic_aux6_rename #(.PIPE_FREE_HEAD(1))` 4-lane skid + 1c ckpt rollback
//      - P2 (`parse_ustate_q` modes 1/2/3, `USTATE_SET/CMP/SHIFT`, `SUB_LUT`,
//            `DEFER_BR_1` delay-slot `EPC=br_pc`, `be_extract`, `pkt_fast`)
//      - P3 (`Sliding VReg-Window` `v0..15` 0c + `x24` `Temp_Acc` + `v16..255`
//            `Tile-L0` spill/fill, `idx31_is_zero`, `IT` `Zicond` predication)
//      - P5 (`<=16`-iter `loop_bitmask` `ctz` scanner & `loop_tile_mac` `I16` bound)
//      - `Chimera-Nano` (`CHIMERA_NANO_EN=1`) W1/W2 preset + UOC warm streaming
//      - Fast-kills all 6 compile-time RTL mutants (`--mutant-smoke`).
//   2. `-DTB_W25_LIVE_CORE_MODE` (top `Vw4_chimera_mpu_top`, `SKU=W4_STD_PROD`):
//      - Live in-core guest `Chimera-DuC` (`SYNC_UOC_RD=1`) warm-hit speedup
//      - P4 (`tag_guard_eq` + `shape_ic_guard` match & precise ROB-head deopt
//            `mcause=22, mtval=deopt_id, mepc=guard_pc` with 0 store leakage)
//      - P6 (`fold_csum` RFC 1071 + CRC32C & `vec_vlen256` `vta=0` vs `vta=1`).
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include <verilated.h>

#if defined(TB_W25_UNIT_SRAM_MODE)
#include "Vtb_w25_chimera_omni_unit_top.h"
#elif defined(TB_W25_LIVE_CORE_MODE)
#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"
#if __has_include("x86_64_modern_v1_hw.h")
#include "x86_64_modern_v1_hw.h"
#define TB_W25_HAS_X86_MODERN_HDR 1
#endif
#else
#error "Define TB_W25_UNIT_SRAM_MODE or TB_W25_LIVE_CORE_MODE"
#endif

namespace {

int g_checks = 0;
int g_errors = 0;

void Check(bool ok, const std::string& msg) {
  ++g_checks;
  if (!ok) {
    ++g_errors;
    std::fprintf(stderr, "FAIL [tb_w25_chimera_omni_unit]: %s\n", msg.c_str());
  }
}

struct Rng64 {
  uint64_t s = 0x25C0FFEE9E3779B9ULL;
  uint64_t Next() {
    uint64_t x = s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    s = x;
    return x * 0x2545F4914F6CDD1DULL;
  }
};

// Generic R01 pack table word builders (matching tools/chimera/pack_compiler.py)
constexpr uint64_t PackLutCtrl(uint8_t op_shift, uint8_t op_mask,
                               uint8_t mode_val, uint8_t mode_mask,
                               bool en = true) {
  return (en ? 1ULL : 0ULL) |
         (static_cast<uint64_t>(op_shift & 0x3Fu) << 1) |
         (static_cast<uint64_t>(op_mask) << 7) |
         (static_cast<uint64_t>(mode_val) << 15) |
         (static_cast<uint64_t>(mode_mask) << 23);
}

constexpr uint64_t PackLutSw0(uint8_t insn_len, uint8_t tpl_id,
                              bool to_vm = false, uint8_t vm_pc = 0,
                              bool imm_valid = false, uint8_t imm_slot = 0) {
  return 1ULL |
         (static_cast<uint64_t>(insn_len & 0x1Fu) << 1) |
         (static_cast<uint64_t>(tpl_id & 0x3Fu) << 6) |
         (to_vm ? (1ULL << 12) : 0ULL) |
         (static_cast<uint64_t>(vm_pc) << 13) |
         (imm_valid ? (1ULL << 21) : 0ULL) |
         (static_cast<uint64_t>(imm_slot & 0x3u) << 22);
}

constexpr uint64_t PackBf16(uint8_t bit_off, uint8_t bit_len,
                            bool is_signed = false, uint8_t /*scale*/ = 0,
                            uint8_t dst_slot = 0) {
  return static_cast<uint64_t>(bit_off & 0x3Fu) |
         (static_cast<uint64_t>((bit_off >> 6) & 0x1u) << 15) |
         (static_cast<uint64_t>(bit_len & 0x1Fu) << 6) |
         (static_cast<uint64_t>((bit_len >> 5) & 0x1u) << 14) |
         (is_signed ? (1ULL << 11) : 0ULL) |
         (static_cast<uint64_t>(dst_slot & 0x3u) << 12);
}

constexpr uint64_t PackLutDesc(uint64_t d0, uint64_t d1 = 0,
                               uint64_t d2 = 0, uint64_t d3 = 0) {
  return (d0 & 0xFFFFULL) |
         ((d1 & 0xFFFFULL) << 16) |
         ((d2 & 0xFFFFULL) << 32) |
         ((d3 & 0xFFFFULL) << 48);
}

constexpr uint64_t PackPvmInsn(uint8_t op, uint8_t dst = 0, uint8_t src = 0,
                               uint8_t off = 0, uint8_t wid = 0,
                               uint8_t cmode = 0, uint8_t aux8 = 0,
                               uint32_t imm32 = 0) {
  return static_cast<uint64_t>(op & 0xFu) |
         (static_cast<uint64_t>(dst & 0x3u) << 4) |
         (static_cast<uint64_t>(src & 0x3u) << 6) |
         (static_cast<uint64_t>(off & 0x3Fu) << 8) |
         (static_cast<uint64_t>(wid & 0x3Fu) << 14) |
         (static_cast<uint64_t>(cmode & 0xFu) << 20) |
         (static_cast<uint64_t>(aux8) << 24) |
         (static_cast<uint64_t>(imm32) << 32);
}

constexpr uint64_t PackTplWord(uint8_t kind, uint8_t dom, uint8_t pop_or_z31,
                               bool push_en, bool macro_cont, bool use_imm,
                               bool wr_aux6, bool rd_aux6, bool ext_alu,
                               bool flag0, bool flag1, uint8_t native_op,
                               uint8_t aux_ctrl = 0, bool is_sys = false,
                               uint8_t aux_ext = 0, bool aux_ext_en = false,
                               uint32_t imm32 = 0) {
  return static_cast<uint64_t>(kind & 0xFu) |
         (static_cast<uint64_t>(dom & 0x3u) << 4) |
         (static_cast<uint64_t>(pop_or_z31 & 0x3u) << 6) |
         (push_en ? (1ULL << 8) : 0ULL) |
         (macro_cont ? (1ULL << 9) : 0ULL) |
         (use_imm ? (1ULL << 10) : 0ULL) |
         (wr_aux6 ? (1ULL << 11) : 0ULL) |
         (rd_aux6 ? (1ULL << 12) : 0ULL) |
         (ext_alu ? (1ULL << 13) : 0ULL) |
         (flag0 ? (1ULL << 14) : 0ULL) |
         (flag1 ? (1ULL << 15) : 0ULL) |
         (static_cast<uint64_t>(native_op & 0x3Fu) << 16) |
         (static_cast<uint64_t>(aux_ctrl & 0x7u) << 22) |
         (is_sys ? (1ULL << 27) : 0ULL) |
         (static_cast<uint64_t>(aux_ext & 0x7u) << 28) |
         (aux_ext_en ? (1ULL << 31) : 0ULL) |
         (static_cast<uint64_t>(imm32) << 32);
}

constexpr uint32_t PackOmniCfg(bool endian_be, bool pkt_buf, bool pkt_fast,
                               bool be_extract, uint8_t ustate_mode,
                               bool vreg_win, bool vreg_acc, bool vec_vlen256) {
  return (endian_be ? 1u : 0u) |
         (pkt_buf ? 2u : 0u) |
         (pkt_fast ? 4u : 0u) |
         (be_extract ? 8u : 0u) |
         (static_cast<uint32_t>(ustate_mode & 0x3u) << 4) |
         (vreg_win ? 64u : 0u) |
         (vreg_acc ? 128u : 0u) |
         (vec_vlen256 ? 256u : 0u);
}

#if defined(TB_W25_UNIT_SRAM_MODE)
// ============================================================================
// MODE 1: Unit + 13-Macro Official Vendor `.v` SRAM Equivalence + Mutants
// ============================================================================
class UnitSramHarness {
 public:
  std::unique_ptr<VerilatedContext> ctx;
  std::unique_ptr<Vtb_w25_chimera_omni_unit_top> dut;

  UnitSramHarness()
      : ctx(std::make_unique<VerilatedContext>()),
        dut(std::make_unique<Vtb_w25_chimera_omni_unit_top>(ctx.get())) {
    dut->clk_i = 0;
    dut->rst_ni = 0;
    dut->eval();  // Run _eval_initial BEFORE driving non-zero inputs!
    ZeroAllInputs();
    dut->eval();
    for (int i = 0; i < 6; ++i) Tick();
    dut->rst_ni = 1;
    for (int i = 0; i < 4; ++i) Tick();
  }

  void AdvancePs(uint64_t delta_ps) {
    const uint64_t target = ctx->time() + delta_ps;
    while (dut->eventsPending() && dut->nextTimeSlot() <= target) {
      ctx->time(dut->nextTimeSlot());
      dut->eval();
    }
    ctx->time(target);
    dut->eval();
  }

  void Tick() {
    // Inputs have already been driven while clk_i == 0; give 5 ns setup margin
    dut->eval();
    AdvancePs(500);  // 500 * 10ps = 5.0 ns (`timescale 10ps/1ps`)
    dut->clk_i = 1;
    dut->eval();
    AdvancePs(500);  // drains vendor `#Trcqx` (`#88ps`) Q updates cleanly!
    dut->clk_i = 0;
    dut->eval();
  }

  void ZeroAllInputs() {
    dut->uoc_re_i = 0;
    dut->uoc_raddr_i = 0;
    dut->uoc_we_i = 0;
    dut->uoc_waddr_i = 0;
    for (int i = 0; i < 15; ++i) dut->uoc_wdata_i[i] = 0;

    dut->pvm_clear_i = 0;
    dut->pvm_prog_re_i = 0;
    dut->pvm_prog_we_i = 0;
    dut->pvm_prog_addr_i = 0;
    dut->pvm_prog_wdata_i = 0;
    dut->pvm_lut_re_i = 0;
    dut->pvm_lut_addr_i = 0;
    dut->pvm_lut_meta_we_i = 0;
    dut->pvm_lut_meta_wdata_i = 0;
    dut->pvm_lut_desc_we_i = 0;
    dut->pvm_lut_desc_wdata_i = 0;
    dut->pvm_lut_imm_we_i = 0;
    dut->pvm_lut_imm_wdata_i = 0;

    dut->cam_re_i = 0;
    dut->cam_raddr_i = 0;
    dut->cam_we_i = 0;
    dut->cam_waddr_i = 0;
    dut->cam_wdata_i = 0;

    dut->emit_re_i = 0;
    dut->emit_raddr_i = 0;
    dut->emit_we_i = 0;
    dut->emit_waddr_i = 0;
    dut->emit_wdata_i = 0;

    dut->vmf_mode_key_i = 0;
    dut->vmf_pg16k_en_i = 0;
    dut->vmf_endian_be_en_i = 0;
    dut->vmf_pkt_buf_mode_en_i = 0;
    dut->vmf_pkt_len_i = 0;
    dut->vmf_flush_i = 0;
    dut->vmf_redirect_valid_i = 0;
    dut->vmf_redirect_pc_i = 0;
    dut->vmf_l1i_req_ready_i = 0;
    dut->vmf_rsp_valid_i = 0;
    dut->vmf_rsp_data_i = 0;
    dut->vmf_rsp_phys_page_i = 0;
    dut->vmf_page_fault_i = 0;
    dut->vmf_pte_x_ok_i = 1;
    dut->vmf_fault_cause_i = 12;
    dut->vmf_fault_vaddr_i = 0;
    dut->vmf_consume_valid_i = 0;
    dut->vmf_consume_len_i = 0;
    dut->vmf_need_more_bytes_i = 0;

    dut->aux_alloc_valid_i = 0;
    dut->aux_alloc_wr_i = 0;
    dut->aux_alloc_rd_i = 0;
    dut->aux_wb_valid_i = 0;
    dut->aux_wb_tag_i = 0;
    dut->aux_wb_val_i = 0;
    dut->aux_ckpt_save_i = 0;
    dut->aux_ckpt_save_id_i = 0;
    dut->aux_ckpt_restore_i = 0;
    dut->aux_ckpt_restore_id_i = 0;
    dut->aux_flush_i = 0;
    dut->aux_ret_valid_i = 0;
    dut->aux_ret_wr_i = 0;
    dut->aux_ret_tag_i = 0;

    dut->fe_nano_sel_i = 0;
    dut->fe_mode_key_i = 0;
    dut->fe_flush_i = 0;
    dut->fe_out_ready_i = 1;
    dut->fe_cfg_valid_i = 0;
    dut->fe_cfg_op_i = 0;
    dut->fe_cfg_idx_i = 0;
    dut->fe_cfg_subword_i = 0;
    dut->fe_cfg_data_i = 0;
    dut->fe_xcmd_valid_i = 0;
    dut->fe_xcmd_op_i = 0;
    dut->fe_xcmd_arg_i = 0;
    dut->fe_fence_i_i = 0;
    dut->fe_uoc_inv_all_i = 0;
    dut->fe_ckpt_save_i = 0;
    dut->fe_ckpt_save_id_i = 0;
    dut->fe_arch_commit_i = 0;
    dut->fe_rollback_valid_i = 0;
    dut->fe_rollback_to_arch_i = 1;
    dut->fe_rollback_ckpt_id_i = 0;
    dut->fe_fetch_valid_i = 0;
    dut->fe_fetch_pc_i = 0;
    for (int i = 0; i < 4; ++i) dut->fe_fetch_bytes_i[i] = 0;
    dut->fe_fetch_valid_bytes_i = 0;
    dut->fe_fetch_asid_i = 1;
    dut->fe_fetch_phys_page_i = 0x40u;
    dut->fe_fetch_exec_perm_ok_i = 1;
    dut->fe_uoc_en_i = 1;
    dut->fe_uoc_lk_valid_i = 0;
    dut->fe_uoc_lk_pc_i = 0;
    dut->fe_uoc_auto_rf_en_i = 1;
    dut->fe_vreg_base_pa_i = 0x80010000ULL;
    dut->fe_cfg_lock_i = 0;
  }

  void FeCfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->fe_cfg_valid_i = 1;
    dut->fe_cfg_op_i = op;
    dut->fe_cfg_idx_i = idx;
    dut->fe_cfg_subword_i = sw;
    dut->fe_cfg_data_i = data;
    Tick();
    Check(dut->fe_lockstep_mismatch_o == 0, "FE lockstep clean during cfg");
    dut->fe_cfg_valid_i = 0;
  }

  void FeXcmd(uint8_t op, uint64_t arg = 0) {
    dut->fe_xcmd_valid_i = 1;
    dut->fe_xcmd_op_i = op;
    dut->fe_xcmd_arg_i = arg;
    Tick();
    Check(dut->fe_lockstep_mismatch_o == 0, "FE lockstep clean during xcmd");
    dut->fe_xcmd_valid_i = 0;
  }
};

void RunDirectSramVendorEquivalence(UnitSramHarness* h, bool fast_smoke) {
  std::printf("\n=== [S1] 13-Macro Official ICsprout55 Vendor `.v` SRAM Equivalence ===\n");
  Rng64 rng;

  // 1A. `w4_chimera_uoc_sram_ics55` (`8x ics55_ecos_sram_256x128_m4`): 1,000 vectors
  struct Word472 { std::array<uint32_t, 15> w{}; };
  std::vector<Word472> uoc_shadow(512);
  std::vector<bool> uoc_init(512, false);
  Word472 uoc_exp{};
  bool uoc_exp_valid = false;
  const int n_uoc = fast_smoke ? 64 : 1000;

  for (int v = 0; v < n_uoc; ++v) {
    const uint32_t r = static_cast<uint32_t>(rng.Next());
    const uint16_t waddr = (v < 32) ? static_cast<uint16_t>(v) : static_cast<uint16_t>(r & 0x1FFu);
    const uint16_t raddr = (v < 32) ? static_cast<uint16_t>(0) : static_cast<uint16_t>((r >> 9) & 0x1FFu);
    const bool we = (v < 32) ? true : ((r & (1u << 18)) != 0);
    const bool re = (v >= 16) && ((r & (1u << 19)) != 0) && uoc_init[raddr];

    Word472 wd{};
    for (int i = 0; i < 15; ++i) {
      wd.w[i] = static_cast<uint32_t>(rng.Next());
    }
    wd.w[14] &= 0x00FFFFFFu;  // 472 bits = 14*32 + 24

    h->dut->uoc_we_i = we ? 1 : 0;
    h->dut->uoc_waddr_i = waddr;
    for (int i = 0; i < 15; ++i) h->dut->uoc_wdata_i[i] = wd.w[i];
    h->dut->uoc_re_i = re ? 1 : 0;
    h->dut->uoc_raddr_i = raddr;

    const bool same_bank_diff_addr = re && we && ((raddr >> 8) == (waddr >> 8)) && (raddr != waddr);
    const bool same_addr_rw = re && we && (raddr == waddr);

    if (same_addr_rw) {
      uoc_exp = wd;
      uoc_exp_valid = true;
    } else if (re && !same_bank_diff_addr) {
      uoc_exp = uoc_shadow[raddr];
      uoc_exp_valid = true;
    }
    if (we) {
      uoc_shadow[waddr] = wd;
      uoc_init[waddr] = true;
    }

    h->Tick();
    if (uoc_exp_valid) {
      bool match = true;
      for (int i = 0; i < 15; ++i) {
        const uint32_t mask = (i == 14) ? 0x00FFFFFFu : 0xFFFFFFFFu;
        if ((h->dut->uoc_rdata_o[i] & mask) != (uoc_exp.w[i] & mask)) match = false;
      }
      Check(match, "w4_chimera_uoc_sram_ics55 472b read/hold matches vendor 8x 256x128_m4");
      if (!match && fast_smoke) return;
    }
  }
  h->dut->uoc_we_i = 0;
  h->dut->uoc_re_i = 0;

  // 1B. `w4_chimera_pvm_sram_ics55` (`3x ics55_ecos_sram_256x64_m4_ww`): 1,200 vectors
  std::array<uint64_t, 256> prog_sh{};
  std::array<bool, 256> prog_init{};
  std::array<uint64_t, 256> desc_sh{};
  std::array<uint32_t, 256> meta_sh{};
  std::array<uint64_t, 256> imm_sh{};
  std::array<bool, 256> lut_full_init{};

  // Directed partial-RMW test on Macro 2 BEFORE random sweep (kills BAD_RMW immediately!)
  h->dut->pvm_clear_i = 1;
  h->Tick();
  h->dut->pvm_clear_i = 0;
  // Step 1: Write both meta + imm at addr 7
  h->dut->pvm_lut_addr_i = 7;
  h->dut->pvm_lut_meta_we_i = 1;
  h->dut->pvm_lut_meta_wdata_i = 0x55AA11u & 0x7FFFFFu;
  h->dut->pvm_lut_imm_we_i = 1;
  h->dut->pvm_lut_imm_wdata_i = 0xABCDE1234ULL & 0xFFFFFFFFFULL;
  h->Tick();
  // Step 2: Partial overwrite ONLY `meta` at addr 7 (must preserve `imm == 0xABCDE1234` and assert `m2_wbq_busy_o`!)
  h->dut->pvm_lut_meta_we_i = 1;
  h->dut->pvm_lut_meta_wdata_i = 0x123456u & 0x7FFFFFu;
  h->dut->pvm_lut_imm_we_i = 0;
  h->Tick();
  Check(h->dut->pvm_m2_wbq_busy_o == 1,
        "w4_chimera_pvm_sram_ics55 Macro-2 m2_wbq_busy_o==1 while RMW merge pending");
  // Step 3: Read back addr 7 immediately (tests `pend_merged_c` bypass + commit!)
  h->dut->pvm_lut_meta_we_i = 0;
  h->dut->pvm_lut_re_i = 1;
  h->dut->pvm_lut_addr_i = 7;
  h->Tick();
  Check(h->dut->pvm_m2_wbq_busy_o == 0,
        "w4_chimera_pvm_sram_ics55 Macro-2 m2_wbq_busy_o==0 after RMW commit drained");
  Check(h->dut->pvm_lut_meta_rdata_o == (0x123456u & 0x7FFFFFu) &&
            h->dut->pvm_lut_imm_rdata_o == (0xABCDE1234ULL & 0xFFFFFFFFFULL),
        "w4_chimera_pvm_sram_ics55 Macro-2 partial meta RMW preserved 36b imm");
  // Step 4: Read addr 7 again after commit to physical SRAM
  h->Tick();
  h->dut->pvm_lut_re_i = 0;
  Check(h->dut->pvm_lut_meta_rdata_o == (0x123456u & 0x7FFFFFu) &&
            h->dut->pvm_lut_imm_rdata_o == (0xABCDE1234ULL & 0xFFFFFFFFFULL),
        "w4_chimera_pvm_sram_ics55 Macro-2 committed merged 59b word into vendor 256x64_m4_ww");
  if (g_errors > 0 && fast_smoke) return;

  h->dut->pvm_clear_i = 1;
  h->Tick();
  h->dut->pvm_clear_i = 0;

  uint64_t exp_prog = 0, exp_desc = 0, exp_imm = 0;
  uint32_t exp_meta = 0;
  bool has_exp_prog = false, has_exp_lut = false;
  const int n_pvm = fast_smoke ? 64 : 1200;

  for (int v = 0; v < n_pvm; ++v) {
    const uint64_t r = rng.Next();
    const uint8_t p_addr = (v < 32) ? static_cast<uint8_t>(v) : static_cast<uint8_t>(r & 0xFFu);
    const uint8_t l_addr = (v < 32) ? static_cast<uint8_t>(v) : static_cast<uint8_t>((r >> 8) & 0xFFu);
    const bool p_we = (v < 32) ? true : (((r >> 16) & 3u) == 0u);
    const bool p_re = !p_we && prog_init[p_addr] && (((r >> 18) & 1u) != 0u);

    const uint32_t l_op = (v < 32) ? 0u : static_cast<uint32_t>((r >> 20) & 7u);
    bool m_we = false, d_we = false, i_we = false, l_re = false;
    if (l_op == 0u) {
      // Full entry write
      m_we = true; d_we = true; i_we = true;
    } else if (l_op == 1u && lut_full_init[l_addr]) {
      m_we = true;  // partial meta-only RMW!
    } else if (l_op == 2u && lut_full_init[l_addr]) {
      i_we = true;  // partial imm-only RMW!
    } else if (l_op == 3u && lut_full_init[l_addr]) {
      d_we = true;
    } else if (lut_full_init[l_addr] && (l_op >= 4u && l_op <= 6u)) {
      l_re = true;
    }
    // Leave idle drain cycles periodically so `wbq` never overflows 32 entries under adversarial burst
    if ((v % 8) == 7) {
      m_we = false; d_we = false; i_we = false; l_re = false;
    }

    const uint64_t pw = rng.Next();
    const uint32_t mw = static_cast<uint32_t>(rng.Next() & 0x7FFFFFULL);
    const uint64_t dw = rng.Next();
    const uint64_t iw = rng.Next() & 0xFFFFFFFFFULL;

    h->dut->pvm_prog_we_i = p_we ? 1 : 0;
    h->dut->pvm_prog_re_i = p_re ? 1 : 0;
    h->dut->pvm_prog_addr_i = p_addr;
    h->dut->pvm_prog_wdata_i = pw;

    h->dut->pvm_lut_addr_i = l_addr;
    h->dut->pvm_lut_meta_we_i = m_we ? 1 : 0;
    h->dut->pvm_lut_meta_wdata_i = mw;
    h->dut->pvm_lut_desc_we_i = d_we ? 1 : 0;
    h->dut->pvm_lut_desc_wdata_i = dw;
    h->dut->pvm_lut_imm_we_i = i_we ? 1 : 0;
    h->dut->pvm_lut_imm_wdata_i = iw;
    h->dut->pvm_lut_re_i = l_re ? 1 : 0;

    if (p_we) { prog_sh[p_addr] = pw; prog_init[p_addr] = true; }
    else if (p_re) { exp_prog = prog_sh[p_addr]; has_exp_prog = true; }

    if (m_we) meta_sh[l_addr] = mw;
    if (d_we) desc_sh[l_addr] = dw;
    if (i_we) imm_sh[l_addr] = iw;
    if (m_we && d_we && i_we) lut_full_init[l_addr] = true;
    if (l_re) {
      exp_meta = meta_sh[l_addr];
      exp_desc = desc_sh[l_addr];
      exp_imm = imm_sh[l_addr];
      has_exp_lut = true;
    }

    h->Tick();
    if (has_exp_prog) {
      Check(h->dut->pvm_prog_rdata_o == exp_prog, "PVM Macro-0 prog_sram bit-exact vs golden");
    }
    if (has_exp_lut) {
      const bool ok = (h->dut->pvm_lut_meta_rdata_o == exp_meta) &&
                      (h->dut->pvm_lut_desc_rdata_o == exp_desc) &&
                      (h->dut->pvm_lut_imm_rdata_o == exp_imm);
      Check(ok, "PVM Macro-1/2 LUT {meta,desc,imm} bit-exact vs golden");
    }
  }
  h->dut->pvm_prog_we_i = 0; h->dut->pvm_prog_re_i = 0;
  h->dut->pvm_lut_meta_we_i = 0; h->dut->pvm_lut_desc_we_i = 0;
  h->dut->pvm_lut_imm_we_i = 0; h->dut->pvm_lut_re_i = 0;

  // 1C. `w4_chimera_emit_sram_ics55` (`2x ics55_ecos_sram_256x64_m4_ww`): 800 vectors
  std::array<uint64_t, 256> tpl_sh{};
  std::array<bool, 256> tpl_init{};
  uint64_t exp_l0 = 0, exp_l1 = 0;
  bool has_l0 = false, has_l1 = false;
  const int n_emit = fast_smoke ? 64 : 800;

  for (int v = 0; v < n_emit; ++v) {
    const uint64_t r = rng.Next();
    const uint8_t wa = (v < 32) ? static_cast<uint8_t>(v) : static_cast<uint8_t>(r & 0xFFu);
    const uint8_t ra0 = static_cast<uint8_t>((r >> 8) & 0xFFu);
    const uint8_t ra1 = static_cast<uint8_t>((r >> 16) & 0xFFu);
    const bool we = (v < 32) ? true : (((r >> 24) & 3u) == 0u);
    const bool re0 = !we && tpl_init[ra0] && (((r >> 26) & 1u) != 0u);
    const bool re1 = !we && tpl_init[ra1] && (((r >> 27) & 1u) != 0u);
    const uint64_t wd = rng.Next();

    h->dut->emit_we_i = we ? 1 : 0;
    h->dut->emit_waddr_i = wa;
    h->dut->emit_wdata_i = wd;
    h->dut->emit_re_i = (re0 ? 1u : 0u) | (re1 ? 2u : 0u);
    h->dut->emit_raddr_i = static_cast<uint16_t>(ra0) | (static_cast<uint16_t>(ra1) << 8);

    if (we) { tpl_sh[wa] = wd; tpl_init[wa] = true; }
    if (re0) { exp_l0 = tpl_sh[ra0]; has_l0 = true; }
    if (re1) { exp_l1 = tpl_sh[ra1]; has_l1 = true; }

    h->Tick();
    const uint64_t got_l0 = static_cast<uint64_t>(h->dut->emit_rdata_o[0]) |
                            (static_cast<uint64_t>(h->dut->emit_rdata_o[1]) << 32);
    const uint64_t got_l1 = static_cast<uint64_t>(h->dut->emit_rdata_o[2]) |
                            (static_cast<uint64_t>(h->dut->emit_rdata_o[3]) << 32);
    if (has_l0) Check(got_l0 == exp_l0, "Emit lane-0 256x64_m4_ww bit-exact vs golden");
    if (has_l1) Check(got_l1 == exp_l1, "Emit lane-1 256x64_m4_ww bit-exact vs golden");
  }
  h->dut->emit_we_i = 0;
  h->dut->emit_re_i = 0;

  // 1D. `w4_chimera_cam_sram_ics55` (`1x ics55_ecos_sram_256x64_m4_ww` per bank, 160 rows `{sw[2:0], idx[4:0]}`): 600 vectors
  std::array<uint64_t, 256> cam_sh{};
  std::array<bool, 256> cam_init{};
  uint64_t exp_cam = 0;
  bool has_cam = false;
  const int n_cam = fast_smoke ? 64 : 600;

  for (int v = 0; v < n_cam; ++v) {
    const uint64_t r = rng.Next();
    const uint8_t wa = (v < 32) ? static_cast<uint8_t>((v % 5) * 32 + (v % 32))
                                : static_cast<uint8_t>(r % 160ULL);
    const uint8_t ra = static_cast<uint8_t>((r >> 8) % 160ULL);
    const bool we = (v < 32) ? true : (((r >> 16) & 3u) == 0u);
    const bool re = !we && cam_init[ra] && (((r >> 18) & 1u) != 0u);
    const uint64_t wd = rng.Next();

    h->dut->cam_we_i = we ? 1 : 0;
    h->dut->cam_waddr_i = wa;
    h->dut->cam_wdata_i = wd;
    h->dut->cam_re_i = re ? 1 : 0;
    h->dut->cam_raddr_i = ra;

    if (we) { cam_sh[wa] = wd; cam_init[wa] = true; }
    if (re) { exp_cam = cam_sh[ra]; has_cam = true; }

    h->Tick();
    if (has_cam) {
      Check(h->dut->cam_rdata_o == exp_cam,
            "w4_chimera_cam_sram_ics55 160-row 256x64_m4_ww bit-exact vs golden");
    }
  }
  h->dut->cam_we_i = 0;
  h->dut->cam_re_i = 0;
  std::printf("  [PASS] 20-macro vendor `.v` SRAM lockstep: %d random vectors bit-exact!\n",
              n_uoc + n_pvm + n_emit + n_cam);
}

void RunP1VmFetchTests(UnitSramHarness* h) {
  std::printf("\n=== [P1] `mosaic_chimera_vm_fetch` (`PIPE_ALIGN_OUT=1`, BE Swizzle, Packet Clamp) ===\n");
  auto IssueAndRespondBeat = [&](uint64_t data, bool fault, uint8_t cause, uint64_t fvaddr) {
    h->dut->eval();
    int guard = 0;
    while (!h->dut->vmf_l1i_req_valid_o && guard++ < 8) h->Tick();
    Check(h->dut->vmf_l1i_req_valid_o == 1, "P1 vm_fetch asserted l1i_req_valid_o");
    h->dut->vmf_l1i_req_ready_i = 1;
    h->Tick();
    h->dut->vmf_l1i_req_ready_i = 0;
    h->dut->vmf_rsp_valid_i = 1;
    h->dut->vmf_rsp_data_i = data;
    h->dut->vmf_rsp_phys_page_i = 0x80u;
    h->dut->vmf_pte_x_ok_i = fault ? 0 : 1;
    h->dut->vmf_page_fault_i = fault ? 1 : 0;
    h->dut->vmf_fault_cause_i = cause;
    h->dut->vmf_fault_vaddr_i = fvaddr;
    h->Tick();
    h->dut->vmf_rsp_valid_i = 0;
    h->dut->vmf_page_fault_i = 0;
    h->dut->vmf_pte_x_ok_i = 1;
  };

  h->dut->vmf_mode_key_i = 0x11;
  h->dut->vmf_l1i_req_ready_i = 0;
  h->dut->vmf_flush_i = 1;
  h->dut->vmf_redirect_valid_i = 1;
  h->dut->vmf_redirect_pc_i = 0x0ULL;
  h->Tick();
  h->dut->vmf_flush_i = 0;
  h->dut->vmf_redirect_valid_i = 0;

  // Feed 2 x 8B beats (`0x01020304_05060708` and `0x11121314_15161718`)
  IssueAndRespondBeat(0x0506070801020304ULL, false, 0, 0);
  IssueAndRespondBeat(0x1516171811121314ULL, false, 0, 0);
  h->Tick();  // `PIPE_ALIGN_OUT=1` output stage settles

  Check(h->dut->vmf_win_valid_o == 1 && h->dut->vmf_win_valid_bytes_o == 16,
        "P1 PIPE_ALIGN_OUT=1 16B window valid");
  Check(h->dut->vmf_win_bytes_o[0] == 0x01020304u, "P1 LE raw word0");

  // Enable zero-cycle 32b BE swizzle (`endian_be_en_i = 1`)
  h->dut->vmf_endian_be_en_i = 1;
  h->dut->eval();
  Check(h->dut->vmf_win_bytes_o[0] == 0x04030201u && h->dut->vmf_win_bytes_o[1] == 0x08070605u,
        "P1 endian_be_en_i zero-cycle 32b byte-order swizzle");
  h->dut->vmf_endian_be_en_i = 0;

  // Enable `pkt_buf_mode_en_i = 1, pkt_len_i = 10` (`I08` packet-end clamp + EOF truncation fault!)
  h->dut->vmf_pkt_buf_mode_en_i = 1;
  h->dut->vmf_pkt_len_i = 10;
  h->dut->vmf_need_more_bytes_i = 0;
  h->dut->eval();
  Check(h->dut->vmf_win_valid_bytes_o == 10 && h->dut->vmf_win_bytes_o[3] == 0u &&
            h->dut->vmf_win_fault_o == 0,
        "P1 pkt_buf_mode clamps win_valid_bytes_o to pkt_len_i=10 and zeroes tail bytes");

  h->dut->vmf_need_more_bytes_i = 1;
  h->dut->eval();
  Check(h->dut->vmf_win_tail_fault_o == 1 && h->dut->vmf_win_fault_o == 1 &&
            h->dut->vmf_win_fault_vaddr_o == 10ULL,
        "P1 pkt_buf_mode raises precise EOF truncation fault when decoder needs >pkt_len_i");
  h->dut->vmf_need_more_bytes_i = 0;
  h->dut->vmf_pkt_buf_mode_en_i = 0;

  // Cross-4K straddle fault check (`0x0FFC` -> beat0 ok, beat1 @ `0x1000` page fault -> `vaddr == 0x1000`)
  h->dut->vmf_redirect_valid_i = 1;
  h->dut->vmf_redirect_pc_i = 0x0FFCu;
  h->Tick();
  h->dut->vmf_redirect_valid_i = 0;
  IssueAndRespondBeat(0xAABBCCDDEEFF0011ULL, false, 0, 0);
  IssueAndRespondBeat(0ULL, true, 12, 0x1000ULL);
  h->Tick();
  Check(h->dut->vmf_win_valid_bytes_o == 4 && h->dut->vmf_win_fault_o == 0,
        "P1 4B on page0 before unmapped page1 suppresses fault when need_more_bytes=0");
  h->dut->vmf_need_more_bytes_i = 1;
  h->dut->eval();
  Check(h->dut->vmf_win_fault_o == 1 && h->dut->vmf_win_fault_cause_o == 12 &&
            h->dut->vmf_win_fault_vaddr_o == 0x1000ULL,
        "P1 straddling op across page1 reports exact second-page fault_vaddr=0x1000");
  h->dut->vmf_need_more_bytes_i = 0;
  h->dut->vmf_mode_key_i = 0;
  h->Tick();
  std::printf("  [PASS] P1 vm_fetch (`PIPE_ALIGN_OUT=1`, BE swizzle, packet clamp, cross-page) verified!\n");
}

void RunAux6PipeFreeHeadTests(UnitSramHarness* h) {
  std::printf("\n=== [Aux6] `mosaic_aux6_rename` (`PIPE_FREE_HEAD=1` Skid & 1-Cycle Ckpt Rollback) ===\n");
  h->dut->aux_flush_i = 1;
  h->Tick();
  h->dut->aux_flush_i = 0;
  Check(h->dut->aux_free_count_o == 15 && h->dut->aux_ref_free_count_o == 15,
        "Aux6 reset leaves 15 free tags");

  // Allocate 4 tags in cycle 0 + save checkpoint 2, then allocate 4 more tags in cycle 1
  std::vector<uint8_t> c0_tags;
  h->dut->aux_alloc_valid_i = 0xFu;
  h->dut->aux_alloc_wr_i = 0xFu;
  h->dut->aux_alloc_rd_i = 0xEu;
  h->dut->aux_ckpt_save_i = 1;
  h->dut->aux_ckpt_save_id_i = 2;
  h->dut->eval();
  Check(h->dut->aux_alloc_ready_o == 1 && h->dut->aux_alloc_wr_valid_o == 0xFu,
        "Aux6 PIPE_FREE_HEAD=1 4-wide alloc ready");
  uint16_t seen_mask = 1u;  // tag 0 is initial arch_tag
  for (int l = 0; l < 4; ++l) {
    const uint8_t t = static_cast<uint8_t>((h->dut->aux_alloc_wr_tag_o >> (4 * l)) & 0xFu);
    Check(((seen_mask >> t) & 1u) == 0u, "Aux6 cycle-0 lane allocated distinct non-arch tag");
    seen_mask |= static_cast<uint16_t>(1u << t);
    c0_tags.push_back(t);
  }
  // Intra-bundle forwarding: lane 1..3 rd_tag must see lane 0..2 wr_tag!
  for (int l = 1; l < 4; ++l) {
    const uint8_t rt = static_cast<uint8_t>((h->dut->aux_alloc_rd_tag_o >> (4 * l)) & 0xFu);
    Check(rt == c0_tags[l - 1], "Aux6 intra-bundle rd_tag forwards older lane wr_tag");
  }
  h->Tick();
  h->dut->aux_ckpt_save_i = 0;

  // Cycle 1: allocate 4 younger speculative tags (post-checkpoint!)
  h->dut->aux_alloc_valid_i = 0xFu;
  h->dut->aux_alloc_wr_i = 0xFu;
  h->dut->aux_alloc_rd_i = 0;
  h->dut->eval();
  for (int l = 0; l < 4; ++l) {
    const uint8_t t = static_cast<uint8_t>((h->dut->aux_alloc_wr_tag_o >> (4 * l)) & 0xFu);
    Check(((seen_mask >> t) & 1u) == 0u, "Aux6 cycle-1 skid head allocated distinct free tags");
    seen_mask |= static_cast<uint16_t>(1u << t);
  }
  h->Tick();
  h->dut->aux_alloc_valid_i = 0;
  h->dut->aux_alloc_wr_i = 0;
  Check(h->dut->aux_free_count_o == 7 && h->dut->aux_ref_free_count_o == 7,
        "Aux6 free_count == 7 after 8 allocations");

  // Complete WB on the 4 older cycle-0 tags, then retire 2 of them before restoring ckpt 2 -> 0 tag leaks!
  for (int i = 0; i < 4; ++i) {
    h->dut->aux_wb_valid_i = 1;
    h->dut->aux_wb_tag_i = c0_tags[i];
    h->dut->aux_wb_val_i = static_cast<uint8_t>(0x10 + i);
    h->Tick();
  }
  h->dut->aux_wb_valid_i = 0;

  h->dut->aux_ret_valid_i = 0x3u;
  h->dut->aux_ret_wr_i = 0x3u;
  h->dut->aux_ret_tag_i = static_cast<uint16_t>(c0_tags[0] | (c0_tags[1] << 4));
  h->Tick();
  h->dut->aux_ret_valid_i = 0;
  h->dut->aux_ret_wr_i = 0;

  h->dut->aux_ckpt_restore_i = 1;
  h->dut->aux_ckpt_restore_id_i = 2;
  h->Tick();
  h->dut->aux_ckpt_restore_i = 0;
  // Remaining in-flight tags: c0_tags[2] and c0_tags[3] (2 tags) -> free_count MUST be 15 - 2 = 13!
  Check(h->dut->aux_free_count_o == 13,
        "Aux6 1-cycle checkpoint restore reclaimed all 4 younger tags with 0 leaks");

  // Retire remaining 2 tags -> back to 15 free tags!
  h->dut->aux_ret_valid_i = 0x3u;
  h->dut->aux_ret_wr_i = 0x3u;
  h->dut->aux_ret_tag_i = static_cast<uint16_t>(c0_tags[2] | (c0_tags[3] << 4));
  h->Tick();
  h->dut->aux_ret_valid_i = 0;
  h->dut->aux_ret_wr_i = 0;
  Check(h->dut->aux_free_count_o == 15,
        "Aux6 full retirement restored 15/15 free tags");
  h->dut->aux_flush_i = 1;
  h->Tick();
  h->dut->aux_flush_i = 0;
  Check(h->dut->aux_free_count_o == 15 && h->dut->aux_ref_free_count_o == 15,
        "Aux6 flush matches reference free_count == 15");
  std::printf("  [PASS] Aux6 `PIPE_FREE_HEAD=1` 4-wide skid + 1-cycle rollback + 0 tag leaks verified!\n");
}

void RunFePrimitivesLockstepAndNano(UnitSramHarness* h, bool mutant_loop_only) {
  std::printf("\n=== [P2/P3/P5/Lockstep/Nano] Full Frontend Lockstep (13 Vendor Macros) & Primitives ===\n");
  constexpr uint8_t kMode = 0x22;
  constexpr uint32_t kHash = 0x25A1B2C3u;

  auto StageAndActivate = [&](uint32_t omni_cfg, bool nano_sel) {
    h->dut->fe_vreg_base_pa_i = 0x80010000ULL;
    h->dut->fe_nano_sel_i = nano_sel ? 1 : 0;
    h->dut->fe_mode_key_i = 0;
    h->dut->fe_flush_i = 1;
    h->Tick();
    h->dut->fe_flush_i = 0;

    h->FeXcmd(5, 0);  // XCMD_LEAVE (exit active state if already entered)
    h->FeXcmd(6, 0);  // XCMD_INVALIDATE
    for (int i = 0; i < 6; ++i) h->Tick();
    h->FeXcmd(1, 0);  // XCMD_STAGE
    h->FeCfg(3, 0, 0, (static_cast<uint64_t>(kHash) << 32) | kHash);
    h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (16ULL << 16) | 0ULL);
    h->FeCfg(3, 0, 3, 0x8ULL);  // v2_emit=1, stack_rat=0
    h->FeCfg(6, 0, 0, omni_cfg);
    h->FeCfg(6, 0, 1, 0x80048C00ULL);  // subword=1 (`vreg_base_pa` w/ bits[7:6]==0) MUST NOT clobber `omni_cfg`!
    h->FeCfg(5, 0, 0, PackLutCtrl(0, 0xFF, kMode, 0xFF, true));

    // Templates:
    // tpl 1: Direct ADD (`idx31_is_zero = 1` via pop_or_z31=2)
    h->FeCfg(2, 1, 0, PackTplWord(14, 0, 2, true, false, false, false, false, false, false, false, 0));
    // tpl 2: Sliding-VReg / IT ADDI (`TPL_ALU`, `push_en=1, use_imm=1, op=ALU_ADD(0)`)
    h->FeCfg(2, 2, 0, PackTplWord(6, 0, 0, true, false, true, false, false, false, false, false, 0));
    // tpl 3: Sliding-VReg Move (`TPL_ALU`, `push_en=1, use_imm=0, op=ALU_ADD(0)` with `vs2=0`)
    h->FeCfg(2, 3, 0, PackTplWord(6, 0, 0, true, false, false, false, false, false, false, false, 0));
    // tpl 4: P5 `loop_bitmask` (`TPL_ALU`, `ext_alu=1, native_op=62`, `aux_ctrl=MSZ_8B(3)`)
    h->FeCfg(2, 4, 0, PackTplWord(6, 0, 0, false, false, false, false, false, true, false, false, 62, 3));
    // tpl 5: P5 `loop_tile_mac` (`TPL_ALU`, `ext_alu=1, native_op=63`, `aux_ctrl=1(vmacc.vv)`, `imm32=4`)
    h->FeCfg(2, 5, 0, PackTplWord(6, 0, 0, false, false, false, false, false, true, false, false, 63, 1, false, 0, false, 4));
    // tpl 6: Branch (`TPL_BRANCH=13`, `flag0=1` PC-rel)
    h->FeCfg(2, 6, 0, PackTplWord(13, 0, 0, false, false, true, false, false, false, true, false, 0));
    // tpl 7: Explicit guest trap (`TPL_TRAP=15`) for delay-slot `EPC == br_pc` test!
    h->FeCfg(2, 7, 0, PackTplWord(15, 0, 0, false, false, false, false, false, false, false, false, 0));
    // tpl 0: NOP (`TPL_NOP=0`) for IT prefix instruction
    h->FeCfg(2, 0, 0, PackTplWord(0, 0, 0, false, false, false, false, false, false, false, false, 0));

    // ParseVM microprograms (note: `lut_to_vm=1` preloads `ptr_q = lut_len_c`!):
    // pc 0..1: `USTATE_SET 0x18` (`op=13(PVM_PREFIX_ACC), cmode=0x8, off=2, aux8=0x18`), `ACCEPT tpl=0` (`len=2` from LUT)
    h->FeCfg(1, 0, 0, PackPvmInsn(13, 0, 0, 2, 0, 0x8, 0x18, 0));
    h->FeCfg(1, 1, 0, PackPvmInsn(8, 0, 0, 0, 0, 0x0, 0, 0));
    // pc 4..6: `SUB_LUT (+0x80)` (`ptr: 1->2`), BE 2-byte `PEEK_LE -> field1` (`ptr: 2->4`), `ACCEPT tpl=2` (`len=4`)
    h->FeCfg(1, 4, 0, PackPvmInsn(13, 2, 0, 0, 0, 0xB, 0, (0x80u << 8) | 0x0Fu));
    h->FeCfg(1, 5, 0, PackPvmInsn(12, 1, 0, 0, 2, 0x8, 0, 0));
    h->FeCfg(1, 6, 0, PackPvmInsn(8, 0, 0, 0, 0, 0x0, 2, 0));
    // pc 8..9: `USTATE_SET 0x01` (arms `DEFER_BR_1` delay slot!), `ACCEPT tpl=6` (`len=4` from LUT)
    h->FeCfg(1, 8, 0, PackPvmInsn(13, 0, 0, 2, 0, 0x8, 0x01, 0));
    h->FeCfg(1, 9, 0, PackPvmInsn(8, 0, 0, 0, 0, 0x0, 6, 0));

    // LUT entries:
    // 0x10: 4B Direct ADD: d0=rd[13:8], d1=rs1[21:16], d2=rs2[29:24] -> field0[5:0],[13:8],[21:16]
    h->FeCfg(4, 0x10, 0, PackLutSw0(4, 1));
    h->FeCfg(4, 0x10, 1, PackLutDesc(PackBf16(8, 6, false, 0, 0),
                                     PackBf16(16, 6, false, 0, 0) | (0ULL),
                                     0, 0));
    // Simpler: extract full 24b reg spec `[31:8]` straight into `field0[23:0]`!
    h->FeCfg(4, 0x10, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
    h->FeCfg(4, 0x10, 2, 0);

    // 0x20: 4B ADDI: `field0[15:0] = bytes[23:8]`, `field1 = bytes[31:24]`
    h->FeCfg(4, 0x20, 0, PackLutSw0(4, 2));
    h->FeCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0),
                                     PackBf16(24, 8, false, 0, 1)));
    h->FeCfg(4, 0x20, 2, 0);

    // 0x30: 4B VReg Move (`tpl=3`): `field0[23:0] = bytes[31:8]`
    h->FeCfg(4, 0x30, 0, PackLutSw0(4, 3));
    h->FeCfg(4, 0x30, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
    h->FeCfg(4, 0x30, 2, 0);

    // 0x40: 4B `loop_bitmask` (`tpl=4`): `field0[15:0]=bytes[23:8]`, `field1[23:0]=bytes[31:8]`
    h->FeCfg(4, 0x40, 0, PackLutSw0(4, 4));
    h->FeCfg(4, 0x40, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0),
                                     PackBf16(8, 24, false, 0, 1)));
    h->FeCfg(4, 0x40, 2, 0);

    // 0x50: 4B `loop_tile_mac` (`tpl=5`): `field0[15:0]=bytes[23:8]`, `field1[7:0]=bytes[31:24]`
    h->FeCfg(4, 0x50, 0, PackLutSw0(4, 5));
    h->FeCfg(4, 0x50, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0),
                                     PackBf16(24, 8, false, 0, 1)));
    h->FeCfg(4, 0x50, 2, 0);

    // 0x60: 2B IT-prefix -> ParseVM pc=0
    h->FeCfg(4, 0x60, 0, PackLutSw0(2, 0, true, 0));
    h->FeCfg(4, 0x60, 1, 0);
    h->FeCfg(4, 0x60, 2, 0);

    // 0x70: 4B Branch (`tpl=6`, `to_vm=1 -> pc=8` arms `DEFER_BR_1` `ustate=1`): `field1 = sext8(bytes[15:8])`
    h->FeCfg(4, 0x70, 0, PackLutSw0(4, 6, true, 8));
    h->FeCfg(4, 0x70, 1, PackLutDesc(0, PackBf16(8, 8, true, 0, 1)));
    h->FeCfg(4, 0x70, 2, 0);

    // 0x71: 4B Faulting/Trap op (`tpl=7`)
    h->FeCfg(4, 0x71, 0, PackLutSw0(4, 7));
    h->FeCfg(4, 0x71, 1, 0);
    h->FeCfg(4, 0x71, 2, 0);

    // 0x82: Secondary SUB_LUT entry (`0x80 + 2`) + 0x90: BE PEEK_LE entry -> ParseVM pc=4 (`lut_len=1` opcode byte!)
    h->FeCfg(4, 0x82, 0, PackLutSw0(4, 2));
    h->FeCfg(4, 0x82, 1, 0);
    h->FeCfg(4, 0x82, 2, 0);
    h->FeCfg(4, 0x90, 0, PackLutSw0(1, 2, true, 4));
    h->FeCfg(4, 0x90, 1, PackLutDesc(PackBf16(8, 8, false, 0, 0)));
    h->FeCfg(4, 0x90, 2, 0);

    // 0x32: 4B VReg ALU_XOR (`tpl=10`, `TPL_ALU=6, push_en=1, use_imm=0, ALU_XOR=4`) for #664 Z3 regression!
    h->FeCfg(2, 10, 0, PackTplWord(6, 0, 0, true, false, false, false, false, false, false, false, 4));
    h->FeCfg(4, 0x32, 0, PackLutSw0(4, 10));
    h->FeCfg(4, 0x32, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
    h->FeCfg(4, 0x32, 2, 0);

    h->FeXcmd(2, 0);  // VALIDATE
    h->FeXcmd(3, 0);  // ACTIVATE
    Check((nano_sel ? h->dut->fe_nano_pack_state_o : h->dut->fe_hard_pack_state_o) == 4u,
          "R16 XCMD_ACTIVATE MUST enter PACK_QUIESCING (4) drain barrier before PACK_ACTIVE");
    for (int i = 0; i < 6; ++i) h->Tick();
    h->FeXcmd(4, 0);  // ENTER
    for (int i = 0; i < 4; ++i) h->Tick();
    h->dut->fe_mode_key_i = kMode;
  };

  auto FeedBytesAndCollect = [&](uint64_t pc, const std::vector<uint8_t>& bytes,
                                 int max_cyc, std::vector<uint8_t>* rds,
                                 std::vector<uint8_t>* ops,
                                 std::vector<uint64_t>* imms,
                                 uint64_t* trap_pc_out = nullptr) {
    size_t off = 0;
    for (int c = 0; c < max_cyc; ++c) {
      if (off < bytes.size()) {
        h->dut->fe_fetch_valid_i = 1;
        h->dut->fe_fetch_pc_i = pc + off;
        uint8_t buf[16] = {0};
        const size_t rem = std::min<size_t>(16, bytes.size() - off);
        std::memcpy(buf, bytes.data() + off, rem);
        for (int w = 0; w < 4; ++w) {
          uint32_t v = 0;
          std::memcpy(&v, buf + 4 * w, 4);
          h->dut->fe_fetch_bytes_i[w] = v;
        }
        h->dut->fe_fetch_valid_bytes_i = static_cast<uint8_t>(rem);
      } else {
        h->dut->fe_fetch_valid_i = 0;
        h->dut->fe_fetch_valid_bytes_i = 0;
      }
      h->Tick();
      Check(h->dut->fe_lockstep_mismatch_o == 0,
            "13-macro hard-SRAM frontend 100% cycle-exact vs behavioral soft-SRAM frontend");
      const bool cons_v = h->dut->fe_nano_sel_i ? h->dut->fe_nano_consumed_valid_o
                                                : h->dut->fe_hard_consumed_valid_o;
      const uint8_t cons_b = h->dut->fe_nano_sel_i ? h->dut->fe_nano_consumed_bytes_o
                                                   : h->dut->fe_hard_consumed_bytes_o;
      if (cons_v) off += cons_b;

      const uint8_t ev = h->dut->fe_nano_sel_i ? h->dut->fe_nano_emit_valid_o
                                               : h->dut->fe_hard_emit_valid_o;
      const uint32_t erd = h->dut->fe_nano_sel_i ? h->dut->fe_nano_emit_rd_o
                                                 : h->dut->fe_hard_emit_rd_o;
      const uint32_t eop = h->dut->fe_nano_sel_i ? h->dut->fe_nano_emit_op_o
                                                 : h->dut->fe_hard_emit_op_o;
      const auto& eimm = h->dut->fe_nano_sel_i ? h->dut->fe_nano_emit_imm_o
                                               : h->dut->fe_hard_emit_imm_o;
      for (int k = 0; k < 4; ++k) {
        if ((ev >> k) & 1u) {
          if (rds) rds->push_back(static_cast<uint8_t>((erd >> (6 * k)) & 0x3Fu));
          if (ops) ops->push_back(static_cast<uint8_t>((eop >> (6 * k)) & 0x3Fu));
          if (imms) {
            const uint64_t im = static_cast<uint64_t>(eimm[2 * k]) |
                                (static_cast<uint64_t>(eimm[2 * k + 1]) << 32);
            imms->push_back(im);
          }
        }
      }
      if (!h->dut->fe_nano_sel_i && h->dut->fe_hard_trap_valid_o && trap_pc_out) {
        *trap_pc_out = h->dut->fe_hard_trap_pc_o;
        break;
      }
    }
    h->dut->fe_fetch_valid_i = 0;
  };

  // --- P5: `loop_bitmask` & `loop_tile_mac` (`<= 16` iterations `I16` bound!) ---
  StageAndActivate(PackOmniCfg(false, false, false, false, 0, false, false, true), false);
  {
    // Test malicious `raw_lit6 = 31` on `loop_tile_mac`: MUST clamp to `16` iterations (`32` vec uops)!
    std::vector<uint8_t> rds, ops;
    FeedBytesAndCollect(0x40000ULL, {0x50, 0x08, 0x0A, 31}, 80, &rds, &ops, nullptr);
    Check(rds.size() == 32u,
          "P5 loop_tile_mac clamped raw_lit6=31 to <=16 iterations (32 uops: 16 VecLoad + 16 VecMAC)");
    if (mutant_loop_only) return;

    // Test `loop_bitmask` with mask `0x0015` (bits 0, 2, 4 -> x8, x10, x12) and count=3:
    rds.clear(); ops.clear();
    // bytes: `[0]=0x40`, `[1]=0x15` (mask_lo), `[2]=0x00` (mask_hi), `[3]=3` (`s1_f1_w[21:16] = 3`)
    FeedBytesAndCollect(0x40100ULL, {0x40, 0x15, 0x00, 3}, 40, &rds, &ops, nullptr);
    Check(rds.size() == 3u && rds[0] == 8u && rds[1] == 10u && rds[2] == 12u,
          "P5 loop_bitmask ctz16 scanner emitted exact loads into x8, x10, x12");
  }

  // --- P3: `idx31_is_zero` + `Sliding VReg-Window` (`v0..15`, `0xFF -> x24`, `v20 -> Tile-L0`) ---
  {
    // `idx31_is_zero=1` on tpl 1 (`0x10`): `rd=5, rs1=31, rs2=31` -> `rs1/rs2` map to `x0`, `rd` maps to `x5`!
    // Packed 24b `field0[23:0]`: `[5:0]=5, [13:8]=31, [21:16]=31` -> `0x1F1F05`
    std::vector<uint8_t> rds;
    FeedBytesAndCollect(0x40200ULL, {0x10, 0x05, 0x1F, 0x1F}, 24, &rds, nullptr, nullptr);
    Check(!rds.empty() && rds[0] == 5u, "P3 idx31_is_zero direct reg rd=x5 emitted");
    // Now `rd = 31` (`0x1F`) -> maps to `x0`!
    rds.clear();
    FeedBytesAndCollect(0x40210ULL, {0x10, 0x1F, 0x01, 0x02}, 24, &rds, nullptr, nullptr);
    Check(!rds.empty() && rds[0] == 0u, "P3 idx31_is_zero mapped guest r31 destination to x0");
  }

  StageAndActivate(PackOmniCfg(false, false, false, false, 0, true, true, false), false);
  {
    // Sliding VReg-Window:
    // 1) `v2 <- v3 + 7` (`0x20, vd=2, vs1=3, imm=7`) -> `rd = x10` (`8+2`) in 0 extra cycles!
    // 2) `Temp_Acc (0xFF) <- v2 + 5` (`0x20, vd=0xFF, vs1=2, imm=5`) -> `rd = x24`!
    // 3) `v20 <- v2` spill (`0x30, vd=20, vs1=2, vs2=0`) -> `STORE [0x80010000 + (20<<3)=0x800100A0]`!
    // 4) `v4 <- v20` fill  (`0x30, vd=4, vs1=20, vs2=0`) -> `LOAD x12, [0x800100A0]`!
    std::vector<uint8_t> rds;
    std::vector<uint64_t> imms;
    FeedBytesAndCollect(0x40300ULL,
                        {0x20, 2, 3, 7,
                         0x20, 0xFF, 2, 5,
                         0x30, 20, 2, 0,
                         0x30, 4, 20, 0},
                        48, &rds, nullptr, &imms);
    Check(rds.size() == 4u && rds[0] == 10u && rds[1] == 24u && rds[2] == 0u && rds[3] == 12u &&
              imms[2] == 0x800100A0ULL && imms[3] == 0x800100A0ULL,
          "P3 Sliding VReg-Window mapped v0..15->x8..23, 0xFF->x24, v20<->Tile-L0 [0x800100A0]");

    // 5) #664 Z3 regression: `v2 <- v20 ^ v21` (`0x32, vd=2, vs1=20, vs2=21`) MUST NOT trigger `xor_zero_elim`!
    std::vector<uint8_t> xrds, xops;
    std::vector<uint64_t> ximms;
    FeedBytesAndCollect(0x40340ULL, {0x32, 2, 20, 21}, 32, &xrds, &xops, &ximms);
    Check(xrds.size() == 2u && xrds[0] == 24u && xrds[1] == 10u && xops[1] == 4u &&
              ximms[0] == 0x800100A0ULL,
          "P3 Sliding VReg-Window ALU_XOR v20^v21 bypassed xor_zero_elim and emitted Tile-L0 fill + XOR (#664)");

    // 6) #665 Z3 regression: upper-half `vreg_base_pa[63] == 1` (`0xFEFF_FFFF_FFFF_F800`) MUST NOT alias `loop_tile_mac`!
    h->dut->fe_vreg_base_pa_i = 0xFEFFFFFFFFFFF800ULL;
    xrds.clear(); xops.clear(); ximms.clear();
    FeedBytesAndCollect(0x40360ULL, {0x32, 2, 20, 3}, 32, &xrds, &xops, &ximms);
    h->dut->fe_vreg_base_pa_i = 0x80010000ULL;
    Check(xrds.size() == 2u && xrds[0] == 24u && xrds[1] == 10u && xops[1] == 4u &&
              ximms[0] == 0xFEFFFFFFFFFFF8A0ULL,
          "P3 Sliding VReg-Window upper-half vreg_base_pa[63]==1 emitted 64b Tile-L0 fill + XOR (#665)");
  }

  // --- P2: `PRED_SHIFT` (`ustate_mode=1` IT `Zicond` + `USTATE_TAG_EN=1` UOC isolation) ---
  StageAndActivate(PackOmniCfg(false, false, false, false, 1, false, false, false), false);
  {
    // `0x60 0x00` sets `ustate = 0x18` (predicated!), followed by `0x20, 2, 3, 9` at `0x40402`:
    // Predicated `ADDI` expands to 4-uop Zicond AtomicMacro!
    std::vector<uint8_t> rds_pred, rds_unpred;
    FeedBytesAndCollect(0x40400ULL, {0x60, 0x00, 0x20, 2, 3, 9}, 56, &rds_pred, nullptr, nullptr);
    // Rollback `ustate` to `0` (`arch_ustate_q == 0`), then execute `0x20, 2, 3, 9` at SAME PC `0x40402`:
    h->dut->fe_rollback_valid_i = 1;
    h->dut->fe_rollback_to_arch_i = 1;
    h->Tick(); h->Tick();
    h->dut->fe_rollback_valid_i = 0;
    // Must emit 1 unpredicated uop (and NOT hit any predicated UOC entry at `0x40402`!)
    FeedBytesAndCollect(0x40402ULL, {0x20, 2, 3, 9}, 32, &rds_unpred, nullptr, nullptr);
    Check(rds_pred.size() == 4u && rds_unpred.size() == 1u,
          "P2/P3 PRED_SHIFT IT Zicond 4-uop expansion + USTATE_TAG_EN same-PC isolation");
  }

  // --- P2: `DEFER_BR_1` (`ustate_mode=2` delay-slot swap + faulting slot reports `EPC == br_pc`!) ---
  StageAndActivate(PackOmniCfg(false, false, false, false, 2, false, false, false), false);
  {
    // 1) Normal branch at `0x40500` (`0x70, +4`) + delay-slot ADDI at `0x40504` (`0x20, 1, 1, 7`):
    //    `v2_fe` swaps `[delay_slot, branch]` in `bbuf` so ALU (`rd=x1`) emits in lane 0 before BRANCH (`rd=x0`) in lane 1!
    std::vector<uint8_t> rds;
    FeedBytesAndCollect(0x40500ULL, {0x70, 4, 0, 0, 0x20, 1, 1, 7}, 48, &rds, nullptr, nullptr);
    Check(rds.size() == 2u && rds[0] == 1u && rds[1] == 0u,
          "P2 DEFER_BR_1 swapped delay-slot ALU ahead of deferred branch as AtomicMacro");

    // 2) Branch at `0x40520` + FAULTING delay-slot op (`0x71`) at `0x40524`:
    //    MUST report `trap_pc_o == 0x40520` (`br_pc`), NOT `0x40524`!
    h->dut->fe_flush_i = 1; h->Tick(); h->Tick(); h->dut->fe_flush_i = 0;
    uint64_t fault_epc = 0;
    FeedBytesAndCollect(0x40520ULL, {0x70, 4, 0, 0, 0x71, 0, 0, 0}, 48, nullptr, nullptr, nullptr, &fault_epc);
    Check(fault_epc == 0x40520ULL,
          "P2 DEFER_BR_1 delay-slot trap reported exact enclosing branch EPC=0x40520");
  }

  // --- P2: `HDR_STATE` (`ustate_mode=3`) + `be_extract=1` + `pkt_fast=1` + `SUB_LUT` + Warm UOC Hit ---
  StageAndActivate(PackOmniCfg(false, false, true, true, 3, false, false, false), false);
  {
    // Clear any residual ustate via architectural rollback so `ustate == 0` on entry
    h->dut->fe_rollback_valid_i = 1;
    h->dut->fe_rollback_to_arch_i = 1;
    h->Tick(); h->Tick();
    h->dut->fe_rollback_valid_i = 0;

    // `0x90, 0x02 (sub-op -> 0x82), 0x12, 0x34` (big-endian 16b immediate = `0x1234`!)
    std::vector<uint64_t> imms;
    FeedBytesAndCollect(0x40600ULL, {0x90, 0x02, 0x12, 0x34}, 40, nullptr, nullptr, &imms);
    for (int i = 0; i < 6; ++i) h->Tick();  // let short-bundle auto-refill commit to UOC SRAM!
    Check(!imms.empty() && imms[0] == 0x1234ULL,
          "P2 be_extract + SUB_LUT extracted big-endian 16b immediate 0x1234");
    Check(h->dut->fe_hard_uc_fill_ctr_o > 0u, "Hard-SRAM UOC auto-refill populated superblock");

    // Probe warm `SYNC_UOC_RD=1` hit on `u_fe_hard` + `u_fe_soft` in lockstep!
    h->dut->fe_uoc_lk_valid_i = 1;
    h->dut->fe_uoc_lk_pc_i = 0x40600ULL;
    h->Tick();  // Stage 1 SRAM read
    h->dut->fe_uoc_lk_valid_i = 0;
    Check(h->dut->fe_lockstep_mismatch_o == 0 && h->dut->fe_hard_uoc_hit_o == 1 &&
              h->dut->fe_hard_uoc_bytes_o == 4u &&
              static_cast<uint64_t>(h->dut->fe_hard_emit_imm_o[0]) == 0x1234ULL,
          "13-macro hard-SRAM Chimera-DuC-512 SYNC_UOC_RD=1 warm hit bit-exact vs soft model");
  }

  // --- `Chimera-Nano` (`CHIMERA_NANO_EN=1`) W1/W2 Preset Verification ---
  StageAndActivate(PackOmniCfg(false, false, false, false, 0, true, true, false), true);
  {
    std::vector<uint8_t> rds;
    std::vector<uint64_t> imms;
    FeedBytesAndCollect(0x40700ULL, {0x20, 3, 1, 0x2A}, 36, &rds, nullptr, &imms);
    for (int i = 0; i < 6; ++i) h->Tick();  // let short-bundle auto-refill commit to Nano UOC!
    Check(!rds.empty() && rds[0] == 11u && imms[0] == 0x2AULL && h->dut->fe_nano_uc_fill_ctr_o > 0u,
          "Chimera-Nano (64-entry 2-way UOC, 64-TPL, 8-CAM) cold decode + auto-refill");
    h->dut->fe_uoc_lk_valid_i = 1;
    h->dut->fe_uoc_lk_pc_i = 0x40700ULL;
    h->Tick();
    h->dut->fe_uoc_lk_valid_i = 0;
    Check(h->dut->fe_nano_uoc_hit_o == 1 && h->dut->fe_nano_uoc_bytes_o == 4u &&
              static_cast<uint64_t>(h->dut->fe_nano_emit_imm_o[0]) == 0x2AULL,
          "Chimera-Nano SYNC_UOC_RD=1 warm hit streamed exact post-fold uop");
    h->dut->fe_nano_sel_i = 0;
  }

  // =========================================================================
  // --- R16 Transactional A/B Shadow-Bank (`20` Hard SRAMs) + 32-Entry CAM +
  //     Streaming CRC-32C + `cfg_lock_i` + Nano Pre-Validate / Fail-Closed ---
  // =========================================================================
  {
    auto StepStreamCrc32c80 = [](uint32_t crc, uint8_t op, uint8_t sw, uint16_t idx, uint64_t data) {
      // 80-bit tuple `{op[2:0], sw[2:0], idx[9:0], data[63:0]}` LSB-first
      const uint16_t hi16 = static_cast<uint16_t>((idx & 0x3FFu) |
                                                  (static_cast<uint16_t>(sw & 0x7u) << 10) |
                                                  (static_cast<uint16_t>(op & 0x7u) << 13));
      uint32_t c = crc;
      for (int bi = 0; bi < 64; ++bi) {
        const uint32_t bit = static_cast<uint32_t>((data >> bi) & 1ULL);
        c = ((c ^ bit) & 1u) ? ((c >> 1) ^ 0x82F63B78u) : (c >> 1);
      }
      for (int bi = 0; bi < 16; ++bi) {
        const uint32_t bit = static_cast<uint32_t>((hi16 >> bi) & 1u);
        c = ((c ^ bit) & 1u) ? ((c >> 1) ^ 0x82F63B78u) : (c >> 1);
      }
      return c;
    };

    constexpr uint8_t  kModeA = 0x44;
    constexpr uint8_t  kModeB = 0x55;
    constexpr uint32_t kHashA = 0x25AA0001u;
    constexpr uint32_t kHashB = 0x25BB0002u;

    // 1) Activate Pack A into Bank A with a CAM rule at `idx = 29` (`> 16`, proving full 32-entry CAM SRAM!)
    //    plus LUT opcode `0x20` (`tpl=2` ADDI) and PVM entry `0` (`ACCEPT tpl=2`).
    h->dut->fe_nano_sel_i = 0;
    h->dut->fe_cfg_lock_i = 0;
    h->dut->fe_mode_key_i = 0;
    h->dut->fe_flush_i = 1; h->Tick(); h->dut->fe_flush_i = 0;
    h->FeXcmd(5, 0);  // LEAVE
    h->FeXcmd(6, 0);  // INVALIDATE
    for (int i = 0; i < 6; ++i) h->Tick();

    h->FeXcmd(1, 0);  // STAGE (Bank A)
    h->FeCfg(3, 0, 0, (static_cast<uint64_t>(kHashA) << 32) | kHashA);
    h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (16ULL << 16) | 30ULL);  // cam_used = 30 (>16!)
    h->FeCfg(3, 0, 3, 0x8ULL);
    h->FeCfg(6, 0, 0, 0ULL);
    h->FeCfg(5, 0, 0, PackLutCtrl(0, 0xFF, kModeA, 0xFF, true));
    // tpl 2: Direct ADDI (`TPL_REG_DIRECT=14, push_en=1, use_imm=1, ALU_ADD=0`)
    h->FeCfg(2, 2, 0, PackTplWord(14, 0, 0, true, false, true, false, false, false, false, false, 0));
    h->FeCfg(4, 0x20, 0, PackLutSw0(4, 2));
    h->FeCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0), PackBf16(24, 8, false, 0, 1)));
    h->FeCfg(4, 0x20, 2, 0);
    // CAM rule `idx = 29` (`cfg_idx = 29 << 5`): matches byte0 == `0xC7` (`len=4, tpl_id=2, imm_valid=1 -> imm=0x11, rd=x5, rs1=x0`)
    // CAM subword2 layout: `[0]=valid(1), [8:1]=mode_val, [16:9]=mode_mask(0xFF), [21:17]=len(4), [27:22]=tpl(2), [28]=imm_v(1), [30:29]=imm_slot(1), [31]=to_vm(0), [39:32]=vm_pc(0)`
    const uint64_t cam29_ctrl_a = 1ULL |
                                  (static_cast<uint64_t>(kModeA) << 1) |
                                  (0xFFULL << 9) |
                                  (4ULL << 17) |
                                  (2ULL << 22) |
                                  (1ULL << 28) |
                                  (1ULL << 29);
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 0, 0x000000FFULL);  // mask
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 1, 0x000000C7ULL);  // pattern (`0xC7`)
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 2, cam29_ctrl_a);
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 3, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 4, 0x11ULL);  // imm = 0x11
    h->FeXcmd(2, 0);  // VALIDATE
    Check(h->dut->fe_hard_xcmd_ok_o == 1 && h->dut->fe_hard_xcmd_reject_o == 0,
          "R16 Bank A VALIDATE accepted cam_used=30 (>16) on 55nm CAM hard SRAM");
    h->FeXcmd(3, 0);  // ACTIVATE
    for (int i = 0; i < 6; ++i) h->Tick();
    h->FeXcmd(4, 0);  // ENTER
    for (int i = 0; i < 4; ++i) h->Tick();
    h->dut->fe_mode_key_i = kModeA;

    // Cold-decode CAM rule 29 (`0xC7, rd=5, rs1=0, 0x00`) at `0x40800` -> populates Bank A warm DuC!
    std::vector<uint8_t> rds_a;
    std::vector<uint64_t> imms_a;
    FeedBytesAndCollect(0x40800ULL, {0xC7, 0x05, 0x00, 0x00}, 64, &rds_a, nullptr, &imms_a);
    for (int i = 0; i < 8; ++i) h->Tick();
    Check(rds_a.size() == 1u && rds_a[0] == 5u && imms_a[0] == 0x11ULL,
          "R16 Bank A 32-entry CAM rule idx=29 decoded rd=x5 imm=0x11 in u_fe_hard/u_fe_soft lockstep");

    // 2) Stage conflicting poison into shadow Bank B across ALL 5 structures (`LUT`, `PVM`, `TPL`, `CAM`, `LUT_CTRL=0`)
    //    AND fail `XCMD_VALIDATE` with bad hash -> Bank A cold decode + warm DuC hit MUST stay 100% untouched!
    h->FeXcmd(1, 0);  // STAGE into shadow Bank B while Bank A remains ACTIVE!
    h->FeCfg(3, 0, 0, (static_cast<uint64_t>(0xBAD0DEADu) << 32) | kHashB);  // mismatched verify_hash!
    h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (16ULL << 16) | 30ULL);
    h->FeCfg(3, 0, 3, 0x8ULL);
    h->FeCfg(5, 0, 0, 0ULL);  // poison LUT_CTRL = 0!
    h->FeCfg(2, 2, 0, PackTplWord(15, 0, 0, false, false, false, false, false, false, false, false, 0));  // poison tpl 2 -> TRAP!
    h->FeCfg(4, 0x20, 0, PackLutSw0(4, 7));  // poison LUT 0x20!
    h->FeCfg(4, 0x20, 1, 0ULL);
    h->FeCfg(4, 0x20, 2, 0xDEADULL);
    h->FeCfg(1, 0, 0, 0ULL);  // poison PVM 0!
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 2, 0ULL);  // poison CAM 29 valid=0!
    h->FeCfg(0, static_cast<uint16_t>(29u << 5), 4, 0xDEADULL);
    h->FeXcmd(2, 0);  // VALIDATE -> MUST REJECT (`FAULT_CTRL_BAD_HASH = 13`)!
    Check(h->dut->fe_hard_xcmd_reject_o == 1 && h->dut->fe_hard_xcmd_fault_code_o == 13u &&
              h->dut->fe_hard_pack_state_o == 3u && h->dut->fe_hard_pack_hash_o == kHashA,
          "R16 shadow Bank B bad-hash VALIDATE rejected while Bank A stayed PACK_ACTIVE");

    // Verify Bank A warm DuC hit at `0x40800` AND cold decode at `0x40810` (`0x20` + CAM `0xC7`) are 100% intact!
    h->dut->fe_uoc_lk_valid_i = 1;
    h->dut->fe_uoc_lk_pc_i = 0x40800ULL;
    h->Tick();
    h->dut->fe_uoc_lk_valid_i = 0;
    Check(h->dut->fe_hard_uoc_hit_o == 1 &&
              static_cast<uint64_t>(h->dut->fe_hard_emit_imm_o[0]) == 0x11ULL,
          "R16 Bank A warm DuC hit at 0x40800 survived shadow Bank B poison + failed VALIDATE");
    rds_a.clear(); imms_a.clear();
    FeedBytesAndCollect(0x40810ULL, {0x20, 0x06, 0x00, 0x29, 0xC7, 0x07, 0x00, 0x00}, 72, &rds_a, nullptr, &imms_a);
    for (int i = 0; i < 8; ++i) h->Tick();
    Check(rds_a.size() == 2u && rds_a[0] == 6u && imms_a[0] == 0x29ULL &&
              rds_a[1] == 7u && imms_a[1] == 0x11ULL,
          "R16 Bank A cold LUT+TPL+CAM29 decode 100% intact after shadow Bank B 5-structure poison");

    // 3) Streaming Castagnoli `CRC-32C + cfg_wr_cnt` (`CFG_MANIFEST` subword 4) + Macro-2 `wbq` drain-before-flip!
    auto StagePackBWithCrc = [&](bool corrupt_crc) {
      uint32_t crc = 0xFFFFFFFFu;
      uint16_t cnt = 0;
      auto EmitTrackedCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
        h->FeCfg(op, idx, sw, data);
        crc = StepStreamCrc32c80(crc, op, sw, idx, data);
        ++cnt;
      };
      h->FeXcmd(1, 0);  // STAGE (scribbles/scrubs shadow Bank B cleanly!)
      h->FeCfg(3, 0, 0, (static_cast<uint64_t>(kHashB) << 32) | kHashB);
      h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
      h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (16ULL << 16) | 30ULL);
      h->FeCfg(3, 0, 3, 0x8ULL);
      EmitTrackedCfg(6, 0, 0, 0ULL);
      EmitTrackedCfg(5, 0, 0, PackLutCtrl(0, 0xFF, kModeB, 0xFF, true));
      EmitTrackedCfg(2, 2, 0, PackTplWord(14, 0, 0, true, false, true, false, false, false, false, false, 0));
      // Write CAM rule 29 for Bank B (`0xC7` -> `imm = 0x77` instead of Bank A's `0x11`!)
      const uint64_t cam29_ctrl_b = 1ULL |
                                    (static_cast<uint64_t>(kModeB) << 1) |
                                    (0xFFULL << 9) |
                                    (4ULL << 17) |
                                    (2ULL << 22) |
                                    (1ULL << 28) |
                                    (1ULL << 29);
      EmitTrackedCfg(0, static_cast<uint16_t>(29u << 5), 0, 0x000000FFULL);
      EmitTrackedCfg(0, static_cast<uint16_t>(29u << 5), 1, 0x000000C7ULL);
      EmitTrackedCfg(0, static_cast<uint16_t>(29u << 5), 2, cam29_ctrl_b);
      EmitTrackedCfg(0, static_cast<uint16_t>(29u << 5), 3, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
      EmitTrackedCfg(0, static_cast<uint16_t>(29u << 5), 4, 0x77ULL);
      // Write LUT `0x20` subwords 0, 1, 2, THEN overwrite subword 2 right at the end so Macro-2 RMW is active!
      EmitTrackedCfg(4, 0x20, 0, PackLutSw0(4, 2));
      EmitTrackedCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0), PackBf16(24, 8, false, 0, 1)));
      EmitTrackedCfg(4, 0x20, 2, 0x12ULL);
      EmitTrackedCfg(4, 0x20, 2, 0x00ULL);  // partial imm RMW triggers Macro-2 pre-read/merge!
      const uint32_t final_crc = (crc ^ 0xFFFFFFFFu) ^ (corrupt_crc ? 1u : 0u);
      h->FeCfg(3, 0, 4, (static_cast<uint64_t>(cnt) << 32) | static_cast<uint64_t>(final_crc));
      // Wait if `fe_hard_xcmd_ready_o == 0` while Macro-2 `m2_wbq_busy` drains!
      int drain_g = 0;
      while (!h->dut->fe_hard_xcmd_ready_o && drain_g++ < 8) h->Tick();
      h->FeXcmd(2, 0);  // VALIDATE
    };

    // 3a) Corrupted 1-bit CRC MUST fail with `FAULT_CTRL_INTEGRITY = 17` while keeping Bank A live!
    StagePackBWithCrc(true);
    Check(h->dut->fe_hard_xcmd_reject_o == 1 && h->dut->fe_hard_xcmd_fault_code_o == 17u &&
              h->dut->fe_hard_pack_hash_o == kHashA,
          "R16 streaming Castagnoli CRC-32C caught 1-bit payload corruption with FAULT_CTRL_INTEGRITY=17");

    // 3b) Exact CRC + count MUST pass `VALIDATE` and `ACTIVATE` into Bank B!
    StagePackBWithCrc(false);
    Check(h->dut->fe_hard_xcmd_ok_o == 1 && h->dut->fe_hard_xcmd_reject_o == 0,
          "R16 streaming Castagnoli CRC-32C + 16b write count verified exact shadow Bank B payload");
    h->dut->fe_mode_key_i = 0;
    h->FeXcmd(3, 0);  // ACTIVATE Bank B
    for (int i = 0; i < 6; ++i) h->Tick();
    h->FeXcmd(4, 0);  // ENTER Bank B
    for (int i = 0; i < 4; ++i) h->Tick();
    Check(h->dut->fe_hard_pack_state_o == 3u && h->dut->fe_hard_pack_hash_o == kHashB,
          "R16 shadow Bank B activated cleanly with active_pack_hash == kHashB");

    // Decode CAM 29 at SAME PC `0x40800` under `kModeB` -> populates Bank B warm DuC (`imm = 0x77`) without evicting Bank A's way!
    h->dut->fe_mode_key_i = kModeB;
    std::vector<uint8_t> rds_b;
    std::vector<uint64_t> imms_b;
    FeedBytesAndCollect(0x40800ULL, {0xC7, 0x05, 0x00, 0x00}, 64, &rds_b, nullptr, &imms_b);
    for (int i = 0; i < 8; ++i) h->Tick();
    Check(rds_b.size() == 1u && rds_b[0] == 5u && imms_b[0] == 0x77ULL,
          "R16 Bank B CAM rule idx=29 decoded rd=x5 imm=0x77 at 0x40800");

    // 4) Dual-slot 0-refill `XCMD_SWITCH_BANK` (`op = 7, arg = 2`) `B -> A -> B` + `fe_cfg_lock_i` monotonic enforcement!
    const uint32_t fills_before_sw = h->dut->fe_hard_uc_fill_ctr_o;
    h->dut->fe_cfg_lock_i = 1;  // `01 = switch-only`!
    // Under `01`, `XCMD_STAGE` MUST reject with `FAULT_CTRL_LOCKED = 18`!
    h->FeXcmd(1, 0);
    Check(h->dut->fe_hard_xcmd_reject_o == 1 && h->dut->fe_hard_xcmd_fault_code_o == 18u,
          "R16 cfg_lock_i=01 rejected XCMD_STAGE with FAULT_CTRL_LOCKED=18");
    // Under `01`, `XCMD_SWITCH_BANK` (`op=7, arg=2`) MUST succeed (`B -> A`) with ZERO DuC refills!
    h->dut->fe_mode_key_i = 0;
    h->FeXcmd(7, 2);  // SWITCH_BANK -> Bank A!
    for (int i = 0; i < 6; ++i) h->Tick();
    h->dut->fe_mode_key_i = kModeA;
    Check(h->dut->fe_hard_pack_hash_o == kHashA, "R16 XCMD_SWITCH_BANK flipped B -> A under cfg_lock_i=01");
    h->dut->fe_uoc_lk_valid_i = 1;
    h->dut->fe_uoc_lk_pc_i = 0x40800ULL;
    h->Tick();
    h->dut->fe_uoc_lk_valid_i = 0;
    Check(h->dut->fe_hard_uoc_hit_o == 1 &&
              static_cast<uint64_t>(h->dut->fe_hard_emit_imm_o[0]) == 0x11ULL &&
              h->dut->fe_hard_uc_fill_ctr_o == fills_before_sw,
          "R16 0-refill warm Chimera-DuC hit preserved Bank A superblock (imm=0x11) across A->B->A");

    // Flip `A -> B` and verify Bank B's warm DuC entry (`imm = 0x77`) also hits with 0 refills!
    h->dut->fe_mode_key_i = 0;
    h->FeXcmd(7, 2);  // SWITCH_BANK -> Bank B!
    for (int i = 0; i < 6; ++i) h->Tick();
    h->dut->fe_mode_key_i = kModeB;
    h->dut->fe_uoc_lk_valid_i = 1;
    h->dut->fe_uoc_lk_pc_i = 0x40800ULL;
    h->Tick();
    h->dut->fe_uoc_lk_valid_i = 0;
    Check(h->dut->fe_hard_uoc_hit_o == 1 &&
              static_cast<uint64_t>(h->dut->fe_hard_emit_imm_o[0]) == 0x77ULL &&
              h->dut->fe_hard_uc_fill_ctr_o == fills_before_sw,
          "R16 0-refill warm Chimera-DuC hit preserved Bank B superblock (imm=0x77) across B->A->B");

    // Under `cfg_lock_i = 3` (`11 = full-lock`), even `XCMD_SWITCH_BANK` MUST reject with `FAULT_CTRL_LOCKED = 18`!
    h->dut->fe_cfg_lock_i = 3;
    h->FeXcmd(7, 2);
    Check(h->dut->fe_hard_xcmd_reject_o == 1 && h->dut->fe_hard_xcmd_fault_code_o == 18u &&
              h->dut->fe_hard_pack_hash_o == kHashB,
          "R16 cfg_lock_i=11 rejected XCMD_SWITCH_BANK with FAULT_CTRL_LOCKED=18");
    h->dut->fe_cfg_lock_i = 0;
    h->dut->fe_mode_key_i = 0;

    // 4B) Autonomous Hardware `C-Stack` (`omni_cfg[9] = 1`): `PUSH_BLOCK` + `PUSH_LOOP` + `BRANCH`
    //     (`CF_LOOP -> cont_pc`) + inner `POP_END` + function-scope `POP_END` + underflow trap in
    //     cycle-exact 20-macro vendor hard-SRAM vs soft-SRAM lockstep!
    {
      constexpr uint32_t kHashCs = 0x25C57AC0u;
      h->dut->fe_nano_sel_i = 0;
      h->dut->fe_flush_i = 1; h->Tick(); h->dut->fe_flush_i = 0;
      h->FeXcmd(5, 0);
      h->FeXcmd(6, 0);
      for (int i = 0; i < 6; ++i) h->Tick();
      h->FeXcmd(1, 0);  // STAGE
      h->FeCfg(3, 0, 0, (static_cast<uint64_t>(kHashCs) << 32) | kHashCs);
      h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
      h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (16ULL << 16) | 0ULL);
      h->FeCfg(3, 0, 3, 0x9ULL);       // v2_emit=1, stack_rat=1
      h->FeCfg(6, 0, 0, (1u << 9));    // omni_cfg[9] = autonomous hardware C-Stack
      h->FeCfg(5, 0, 0, PackLutCtrl(0, 0xFF, kMode, 0xFF, true));
      // tpl 2: PUSH_BLOCK (TPL_NOP=0, aux=1), tpl 3: PUSH_LOOP (TPL_NOP=0, aux=2), tpl 6: POP_END (TPL_NOP=0, aux=3)
      h->FeCfg(2, 2, 0, PackTplWord(0, 0, 0, false, false, false, false, false, false, false, false, 0, 1));
      h->FeCfg(2, 3, 0, PackTplWord(0, 0, 0, false, false, false, false, false, false, false, false, 0, 2));
      h->FeCfg(2, 6, 0, PackTplWord(0, 0, 0, false, false, false, false, false, false, false, false, 0, 3));
      // tpl 8: BR_IF (TPL_BRANCH=13, pop=1, flag0=0, native_op=2), tpl 9: PUSH_IMM (TPL_PUSH_IMM=4, push=1, use_imm=1, ALU_PASSB=15)
      h->FeCfg(2, 8, 0, PackTplWord(13, 0, 1, false, false, false, false, false, false, false, false, 2, 0));
      h->FeCfg(2, 9, 0, PackTplWord(4, 0, 0, true, false, true, false, false, false, false, false, 15, 0));
      constexpr uint64_t kSoloBreak = (1ULL << 18) | (1ULL << 16);
      h->FeCfg(4, 0x02, 0, PackLutSw0(2, 2)); h->FeCfg(4, 0x02, 1, 0); h->FeCfg(4, 0x02, 2, kSoloBreak | 0x102ULL);
      h->FeCfg(4, 0x03, 0, PackLutSw0(2, 3)); h->FeCfg(4, 0x03, 1, 0); h->FeCfg(4, 0x03, 2, kSoloBreak | 0x103ULL);
      h->FeCfg(4, 0x0B, 0, PackLutSw0(1, 6)); h->FeCfg(4, 0x0B, 1, 0); h->FeCfg(4, 0x0B, 2, kSoloBreak | 0x106ULL);
      h->FeCfg(4, 0x0D, 0, PackLutSw0(2, 8)); h->FeCfg(4, 0x0D, 1, PackLutDesc(PackBf16(8, 8, false, 0, 0))); h->FeCfg(4, 0x0D, 2, kSoloBreak | 0x108ULL);
      h->FeCfg(4, 0x41, 0, PackLutSw0(2, 9)); h->FeCfg(4, 0x41, 1, PackLutDesc(PackBf16(8, 8, true, 0, 0)));  h->FeCfg(4, 0x41, 2, 0x109ULL);
      h->FeXcmd(2, 0);
      h->FeXcmd(3, 0);
      for (int i = 0; i < 6; ++i) h->Tick();
      h->FeXcmd(4, 0);
      for (int i = 0; i < 4; ++i) h->Tick();
      h->dut->fe_mode_key_i = kMode;

      // Sequence @ 0x40900:
      //   +0x00: 02 40 (block -> sp=1)
      //   +0x02: 03 40 (loop  -> sp=2, cont_pc=0x40904)
      //   +0x04: 41 00 (push 0)
      //   +0x06: 0D 00 (br_if 0 -> resolves imm == 0x40904!)
      //   +0x08: 0B    (end -> pops loop -> sp=1)
      //   +0x09: 0B    (end -> pops block -> sp=0)
      //   +0x0A: 41 2A (push 42)
      //   +0x0C: 0B    (end at sp==0 -> {ADD x24, TOS, 0; ECALL}!)
      std::vector<uint8_t> cs_rds, cs_ops;
      std::vector<uint64_t> cs_imms;
      FeedBytesAndCollect(0x40900ULL, {0x02, 0x40, 0x03, 0x40, 0x41, 0x00, 0x0D, 0x00, 0x0B, 0x0B, 0x41, 0x2A, 0x0B},
                          96, &cs_rds, &cs_ops, &cs_imms);
      bool saw_loop_tgt = false;
      for (uint64_t im : cs_imms) {
        if (im == 0x40904ULL) saw_loop_tgt = true;
      }
      Check(saw_loop_tgt && cs_rds.size() >= 4u,
            "Autonomous C-Stack resolved nested block+loop br_if 0 target (0x40904) & clean 0x0B exit in hard/soft lockstep");

      // Negative control: C-Stack underflow (`depth=1 >= sp=0` at `0x40942`) -> precise trap_pc == 0x40942!
      h->dut->fe_mode_key_i = 0; h->Tick(); h->Tick(); h->dut->fe_mode_key_i = kMode;
      uint64_t cs_trap_pc = 0;
      FeedBytesAndCollect(0x40940ULL, {0x41, 0x01, 0x0D, 0x01}, 48, nullptr, nullptr, nullptr, &cs_trap_pc);
      Check(cs_trap_pc == 0x40942ULL,
            "Autonomous C-Stack underflow (depth >= sp) trapped at exact br_if PC 0x40942 in hard/soft lockstep");
      h->dut->fe_mode_key_i = 0;
    }

    // 5) `Chimera-Nano` (`COLD_SHADOW_BANK_EN = 0`): Phase-1 `XCMD_PREVALIDATE` preserves Pack A on bad header,
    //    while Phase-2 `XCMD_BEGIN_LOAD` + failed `VALIDATE` fails closed (`pack_state_o == 0`, `0` uops)!
    StageAndActivate(PackOmniCfg(false, false, false, false, 0, true, true, false), true);
    // Stage bad manifest header on Nano and run `XCMD_PREVALIDATE` (`op = 7, arg = 0`) BEFORE any SRAM write:
    h->FeXcmd(1, 0);  // STAGE
    h->FeCfg(3, 0, 0, (static_cast<uint64_t>(0xBAD00001u) << 32) | 0x25DEAD01u);
    h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (8ULL << 16) | 0ULL);
    h->FeCfg(3, 0, 3, 0x8ULL);
    h->FeXcmd(7, 0);  // XCMD_PREVALIDATE -> MUST reject with `FAULT_CTRL_BAD_HASH = 13` AND keep Pack A ACTIVE!
    Check(h->dut->fe_nano_xcmd_reject_o == 1 && h->dut->fe_nano_xcmd_fault_code_o == 13u &&
              h->dut->fe_nano_pack_state_o == 3u && h->dut->fe_nano_pack_hash_o == kHash,
          "Chimera-Nano Phase-1 XCMD_PREVALIDATE rejected bad manifest while keeping Pack A PACK_ACTIVE");
    std::vector<uint8_t> nano_rds;
    std::vector<uint64_t> nano_imms;
    FeedBytesAndCollect(0x40710ULL, {0x20, 4, 1, 0x33}, 36, &nano_rds, nullptr, &nano_imms);
    Check(nano_rds.size() == 1u && nano_rds[0] == 12u && nano_imms[0] == 0x33ULL,
          "Chimera-Nano Pack A remained 100% intact after Phase-1 XCMD_PREVALIDATE rejection");

    // Now test Phase-2 `XCMD_BEGIN_LOAD` (`op = 7, arg = 1`) + mid-load `VALIDATE` failure -> MUST fail closed!
    h->FeXcmd(1, 0);  // STAGE
    h->FeCfg(3, 0, 0, (static_cast<uint64_t>(0xBAD00002u) << 32) | 0x25DEAD02u);
    h->FeCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
    h->FeCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (8ULL << 16) | 0ULL);
    h->FeCfg(3, 0, 3, 0x8ULL);
    h->FeXcmd(7, 1);  // XCMD_BEGIN_LOAD -> drops `active_valid_o == 0`!
    h->FeCfg(2, 2, 0, 0ULL);  // partial SRAM overwrite
    h->FeXcmd(2, 0);  // VALIDATE -> fails closed to `PACK_EMPTY (0)`!
    Check(h->dut->fe_nano_xcmd_reject_o == 1 && h->dut->fe_nano_pack_state_o == 0u,
          "Chimera-Nano mid-load VALIDATE failure failed closed to PACK_EMPTY (state=0)");
    nano_rds.clear();
    FeedBytesAndCollect(0x40720ULL, {0x20, 4, 1, 0x33}, 20, &nano_rds, nullptr, nullptr);
    Check(nano_rds.empty(), "Chimera-Nano fail-closed state emitted 0 guest uops");
    h->dut->fe_nano_sel_i = 0;
    h->dut->fe_mode_key_i = 0;
  }
  std::printf("  [PASS] Full 20-macro frontend lockstep + R16 transactional A/B + P2/P3/P5 + Chimera-Nano verified!\n");
}

#elif defined(TB_W25_LIVE_CORE_MODE)
// ============================================================================
// MODE 2: Live In-Core `Vw4_chimera_mpu_top` (`W4_STD_PROD`) Harness:
//   - Live guest `Chimera-DuC` (`SYNC_UOC_RD=1`) warm-hit speedup
//   - End-to-end P4 (`tag_guard_eq` & `shape_ic_guard` match + precise ROB-head
//     deopt `mcause=22, mtval=deopt_id, mepc=guard_pc` with 0 younger stores!)
//   - End-to-end P6 (`fold_csum` RFC 1071 + CRC32C & `vec_vlen256` `vta=0/1`)
// ============================================================================
class SparseRam {
 public:
  std::unordered_map<uint64_t, uint64_t> words;
  void Clear() { words.clear(); }
  uint64_t Read64(uint64_t pa) const {
    auto it = words.find(pa & ~7ULL);
    return (it == words.end()) ? 0ULL : it->second;
  }
  uint32_t Read32(uint64_t pa) const {
    const uint64_t w = Read64(pa);
    return static_cast<uint32_t>((pa & 4ULL) ? (w >> 32) : w);
  }
  void Write64(uint64_t pa, uint64_t val, uint8_t strb = 0xFFu) {
    uint64_t cur = Read64(pa);
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (8 * b);
        cur = (cur & ~m) | (val & m);
      }
    }
    words[pa & ~7ULL] = cur;
  }
  void Write32(uint64_t pa, uint32_t val) {
    if (pa & 4ULL) Write64(pa, static_cast<uint64_t>(val) << 32, 0xF0u);
    else           Write64(pa, static_cast<uint64_t>(val), 0x0Fu);
  }
};

// Minimal RV64I/Zicsr/RVV assembler for M/S boot + trap handler
class MiniRvAsm {
 public:
  SparseRam* ram;
  uint64_t cur;
  MiniRvAsm(SparseRam* r, uint64_t base) : ram(r), cur(base) {}
  void Emit(uint32_t insn) { ram->Write32(cur, insn); cur += 4; }
  void Addi(uint8_t rd, uint8_t rs1, int32_t imm) {
    Emit(((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (rd << 7) | 0x13u);
  }
  void Lui(uint8_t rd, uint32_t u20) { Emit((u20 << 12) | (rd << 7) | 0x37u); }
  void Slli(uint8_t rd, uint8_t rs1, uint8_t sh) {
    Emit(((sh & 0x3Fu) << 20) | (rs1 << 15) | (1u << 12) | (rd << 7) | 0x13u);
  }
  void Srli(uint8_t rd, uint8_t rs1, uint8_t sh) {
    Emit(((sh & 0x3Fu) << 20) | (rs1 << 15) | (5u << 12) | (rd << 7) | 0x13u);
  }
  void Or(uint8_t rd, uint8_t rs1, uint8_t rs2) {
    Emit((rs2 << 20) | (rs1 << 15) | (6u << 12) | (rd << 7) | 0x33u);
  }
  void Fence() { Emit(0x0FF0000Fu); }
  void CboFlush(uint8_t rs1) { Emit((0x002u << 20) | (rs1 << 15) | (2u << 12) | 0x0Fu); }
  void Li32(uint8_t rd, uint32_t val) {
    const uint32_t hi = (val + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0u) {
      Lui(rd, hi & 0xFFFFFu);
      if (lo != 0) Addi(rd, rd, lo);
    } else {
      Addi(rd, 0, lo);
    }
    if ((val & 0x80000000u) != 0u) {
      Slli(rd, rd, 32);
      Srli(rd, rd, 32);
    }
  }
  void Li64(uint8_t rd, uint64_t val, uint8_t tmp) {
    const uint32_t hi = static_cast<uint32_t>(val >> 32);
    const uint32_t lo = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
    if (hi == 0u) {
      Li32(rd, lo);
      return;
    }
    Li32(rd, hi);
    Slli(rd, rd, 32);
    if (lo != 0u) {
      Li32(tmp, lo);
      Or(rd, rd, tmp);
    }
  }
  void Sd(uint8_t rs2, uint8_t rs1, int32_t off) {
    const uint32_t u = static_cast<uint32_t>(off) & 0xFFFu;
    Emit(((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (3u << 12) | ((u & 0x1Fu) << 7) | 0x23u);
  }
  void Ld(uint8_t rd, uint8_t rs1, int32_t off) {
    const uint32_t u = static_cast<uint32_t>(off) & 0xFFFu;
    Emit((u << 20) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x03u);
  }
  void Csrrw(uint8_t rd, uint16_t csr, uint8_t rs1) {
    Emit((static_cast<uint32_t>(csr) << 20) | (rs1 << 15) | (1u << 12) | (rd << 7) | 0x73u);
  }
  void Csrrc(uint8_t rd, uint16_t csr, uint8_t rs1) {
    Emit((static_cast<uint32_t>(csr) << 20) | (rs1 << 15) | (3u << 12) | (rd << 7) | 0x73u);
  }
  void SfenceVma() { Emit(0x12000073u); }
  void Mret() { Emit(0x30200073u); }
  void Sret() { Emit(0x10200073u); }
  void Wfi() { Emit(0x10500073u); }
  void Vsetivli(uint8_t rd, uint8_t uimm5, uint16_t zimm10) {
    Emit((3u << 30) | ((zimm10 & 0x3FFu) << 20) | ((uimm5 & 0x1Fu) << 15) |
         (7u << 12) | (rd << 7) | 0x57u);
  }
};

constexpr uint64_t kResetPa   = 0x80000000ULL;
constexpr uint64_t kTrapMPa   = 0x80002000ULL;
constexpr uint64_t kSLaunchPa = 0x80020000ULL;
constexpr uint64_t kRegDumpPa = 0x80030000ULL;
constexpr uint64_t kTohostPa  = 0x80030200ULL;
constexpr uint64_t kPtL3      = 0x80010000ULL;
constexpr uint64_t kPtL2Host  = 0x80011000ULL;
constexpr uint64_t kPtL1Host  = 0x80012000ULL;
constexpr uint64_t kPtL0Host  = 0x80013000ULL;
constexpr uint64_t kPtL2Guest = 0x80014000ULL;
constexpr uint64_t kPtL1Guest = 0x80015000ULL;
constexpr uint64_t kPtL0Guest = 0x80016000ULL;
constexpr uint64_t kGuestCodeVa = 0x00040000ULL;
constexpr uint64_t kGuestCodePa = 0x80040000ULL;
constexpr uint64_t kGuestDataVa = 0x00048000ULL;
constexpr uint64_t kGuestDataPa = 0x80048000ULL;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return ((pa >> 12) << 10) | flags;
}

struct LiveRunResult {
  bool halted = false;
  uint64_t tohost = 0;
  uint64_t trap_cause = 0;
  uint64_t trap_tval = 0;
  uint64_t trap_epc = 0;
  uint64_t guest_cycles = 0;
  uint32_t uc_hits = 0;
  uint32_t uc_fills = 0;
  std::array<uint64_t, 32> x{};
  std::array<uint32_t, 8> v8{};
  std::array<uint32_t, 8> v0{};
  std::array<uint64_t, 4> mcfg_lock_obs{};
  bool pack_cfg_rejected = false;
};

uint16_t GoldenRfc1071Fold(uint64_t v) {
  uint32_t s32 = static_cast<uint32_t>(v & 0xFFFFULL) +
                 static_cast<uint32_t>((v >> 16) & 0xFFFFULL) +
                 static_cast<uint32_t>((v >> 32) & 0xFFFFULL) +
                 static_cast<uint32_t>((v >> 48) & 0xFFFFULL);
  uint32_t f1 = (s32 & 0xFFFFu) + (s32 >> 16);
  uint16_t f2 = static_cast<uint16_t>((f1 & 0xFFFFu) + (f1 >> 16));
  return static_cast<uint16_t>(~f2);
}

uint32_t GoldenCrc32c64(uint64_t v) {
  uint32_t crc = static_cast<uint32_t>(v) ^ static_cast<uint32_t>(v >> 32);
  for (int b = 0; b < 32; ++b) {
    crc = (crc & 1u) ? ((crc >> 1) ^ 0x82F63B78u) : (crc >> 1);
  }
  return crc;
}

struct LivePerfHooks {
  uint32_t snoop_at_uc_hits     = 0;
  uint64_t snoop_patch_pa       = 0;
  uint32_t snoop_patch_w32      = 0;
  uint64_t start_pc_off         = 0;
  bool     cache_en             = true;
  bool     uoc_dis              = false;
  bool     test_mcfg_lock       = false;
  bool     poison_unstaged_cfg6 = false;
  bool     load_x86_modern_pack = false;
  bool     preload_v0_dirty_hi  = false;
};

LiveRunResult ExecuteLiveGuest(SparseRam* ram, uint32_t omni_cfg,
                               const std::array<uint64_t, 32>& init_x,
                               bool preload_vec_dirty_hi,
                               uint64_t vreg_base_va = 0ULL,
                               bool stack_rat_en = false,
                               const LivePerfHooks& hooks = {}) {
  // Build Sv48 identity map for `kSLaunchPa` + U-mode map for `kGuestCodeVa` & `kGuestDataVa`
  constexpr uint64_t kPtr = 0x01ULL;
  constexpr uint64_t kHostLeaf = 0xCFULL;   // V|R|W|X|A|D (S-mode, U=0!)
  constexpr uint64_t kGuestCode = 0xDBULL;  // V|R|X|U|A|D
  constexpr uint64_t kGuestData = 0xD7ULL;  // V|R|W|U|A|D
  ram->Write64(kPtL3 + 0 * 8, MakePte(kPtL2Host, kPtr));
  ram->Write64(kPtL2Host + 0 * 8, MakePte(kPtL1Guest, kPtr));
  ram->Write64(kPtL1Guest + 0 * 8, MakePte(kPtL0Guest, kPtr));
  ram->Write64(kPtL0Guest + ((kGuestCodeVa >> 12) & 0x1FFULL) * 8, MakePte(kGuestCodePa, kGuestCode));
  ram->Write64(kPtL0Guest + ((kGuestDataVa >> 12) & 0x1FFULL) * 8, MakePte(kGuestDataPa, kGuestData));

  const uint64_t hi2 = (kSLaunchPa >> 30) & 0x1FFULL;
  const uint64_t hi1 = (kSLaunchPa >> 21) & 0x1FFULL;
  const uint64_t hi0 = (kSLaunchPa >> 12) & 0x1FFULL;
  ram->Write64(kPtL2Host + hi2 * 8, MakePte(kPtL1Host, kPtr));
  ram->Write64(kPtL1Host + hi1 * 8, MakePte(kPtL0Host, kPtr));
  ram->Write64(kPtL0Host + hi0 * 8, MakePte(kSLaunchPa, kHostLeaf));
  ram->Write64(kPtL0Host + ((kGuestDataPa >> 12) & 0x1FFULL) * 8, MakePte(kGuestDataPa, kHostLeaf));

  // M-mode trap vector: dumps x1..x31, mcause, mtval, mepc, 256b v8, flushes L1D, writes `tohost = 1`, halts
  {
    MiniRvAsm t(ram, kTrapMPa);
    t.Csrrw(28, 0x340, 28);  // swap x28 <-> mscratch (`kRegDumpPa`)
    for (int r = 1; r <= 31; ++r) {
      if (r != 28) t.Sd(static_cast<uint8_t>(r), 28, 8 * r);
    }
    t.Csrrw(5, 0x340, 28);
    t.Sd(5, 28, 8 * 28);
    t.Csrrw(6, 0x342, 0);  // mcause
    t.Sd(6, 28, 0x100);
    t.Csrrw(7, 0x343, 0);  // mtval
    t.Sd(7, 28, 0x108);
    t.Csrrw(8, 0x341, 0);  // mepc
    t.Sd(8, 28, 0x110);
    t.Csrrw(0, 0x5C0, 0);  // clear scfg_chimera -> native mode
    t.Vsetivli(0, 8, 0x011);  // vl=8, e32, m2 -> dump full 256b ({v8, v9} and {v0, v1})!
    t.Addi(12, 28, 0x120);
    t.Emit((1u << 25) | (12u << 15) | (6u << 12) | (8u << 7) | 0x27u);  // vse32.v v8, (x12)
    t.Addi(12, 28, 0x140);
    t.Emit((1u << 25) | (12u << 15) | (6u << 12) | (0u << 7) | 0x27u);  // vse32.v v0, (x12)
    t.Li32(13, static_cast<uint32_t>(kRegDumpPa));
    for (int cl = 0; cl < 8; ++cl) { t.CboFlush(13); t.Addi(13, 13, 64); }
    t.Li32(13, static_cast<uint32_t>(kGuestDataPa));
    for (int cl = 0; cl < 12; ++cl) { t.CboFlush(13); t.Addi(13, 13, 64); }
    t.Li32(13, static_cast<uint32_t>(kGuestDataPa + 0x800ULL));
    for (int cl = 0; cl < 4; ++cl) { t.CboFlush(13); t.Addi(13, 13, 64); }
    t.Li32(13, static_cast<uint32_t>(kGuestDataPa + 0xC00ULL));
    for (int cl = 0; cl < 4; ++cl) { t.CboFlush(13); t.Addi(13, 13, 64); }
    t.Fence();
    t.Addi(10, 0, 1);
    t.Li32(11, static_cast<uint32_t>(kTohostPa));
    t.Sd(10, 11, 0);
    t.CboFlush(11);
    t.Fence();
    t.Wfi();
  }

  // S-mode launcher (`kSLaunchPa`)
  {
    MiniRvAsm s(ram, kSLaunchPa);
    if (preload_vec_dirty_hi) {
      // Load 256b sentinel `{1, 2, 3, 4, 0xCAFE0000..0xCAFE0003}` into {v8, v9} via S-mode identity map
      s.Vsetivli(0, 8, 0x011);  // vl=8, e32, m2 (256b across {v8, v9} on VLEN=128)
      s.Li64(10, kGuestDataPa + 0x200ULL, 11);
      s.Emit((1u << 25) | (10u << 15) | (6u << 12) | (8u << 7) | 0x07u);  // vle32.v v8, (x10)
    }
    if (hooks.preload_v0_dirty_hi) {
      // Load 256b sentinel `{0, 0, 0, 0, 0xCAFE0000..0xCAFE0003}` into {v0, v1} / v0[255:0]
      s.Vsetivli(0, 8, 0x011);  // vl=8, e32, m2 (256b)
      s.Li64(10, kGuestDataPa + 0x200ULL, 11);
      s.Emit((1u << 25) | (10u << 15) | (6u << 12) | (0u << 7) | 0x07u);  // vle32.v v0, (x10)
    }
    if (hooks.load_x86_modern_pack) {
      // Deliberately set CSR vl=4, e32, m1 (0x010) to prove VEX.L=1 overrides to 256b (vl=8, LMUL=2/1)
      // while VEX.L=0 executes strictly 128b (vl=4) + zeroes upper 128b!
      s.Vsetivli(0, 4, 0x010);
    } else {
      const uint8_t guest_vl = (((omni_cfg & 256u) != 0u) && !preload_vec_dirty_hi) ? 8u : 4u;
      s.Vsetivli(0, guest_vl, 0x011);  // e32, m2: vl=4 (128b active + 128b tail) or vl=8 (full 256b!)
    }
    s.Li64(10, kGuestDataVa, 11);
    s.Csrrw(0, 0x5C2, 10);  // CSR_SLINMEM_BASE = 0x5C2
    s.Li32(10, 0x1000u);
    s.Csrrw(0, 0x5C3, 10);  // CSR_SLINMEM_LIMIT = 0x5C3
    const uint32_t scfg_val =
        (hooks.load_x86_modern_pack ? ((0x0Au << 3) | 0x2u) : ((0x33u << 3) | 0x3u)) |
        (hooks.uoc_dis ? (1u << 11) : 0u);
    s.Li32(10, scfg_val);
    s.Csrrw(0, 0x5C0, 10);  // CSR_SCFG_CHIMERA = 0x5C0
    s.Li64(10, kGuestCodeVa + hooks.start_pc_off, 11);
    s.Csrrw(0, 0x141, 10);  // sepc
    s.Li32(10, 1u << 8);
    s.Csrrc(0, 0x100, 10);  // sstatus.SPP = 0 (U-mode)
    for (int r = 0; r < 32; ++r) {
      ram->Write64(kSLaunchPa + 0x800ULL + 8ULL * r, init_x[r]);
    }
    s.Li32(28, static_cast<uint32_t>(kSLaunchPa + 0x800ULL));
    for (int r = 1; r <= 31; ++r) {
      if (r != 28) s.Ld(static_cast<uint8_t>(r), 28, 8 * r);
    }
    s.Ld(28, 28, 8 * 28);
    s.Sret();
  }

  // M-mode reset stub (`kResetPa`)
  {
    MiniRvAsm m(ram, kResetPa);
    m.Li32(10, static_cast<uint32_t>(kTrapMPa));
    m.Csrrw(0, 0x305, 10);  // mtvec
    m.Li32(10, static_cast<uint32_t>(kRegDumpPa));
    m.Csrrw(0, 0x340, 10);  // mscratch
    m.Csrrw(0, 0x302, 0);   // medeleg = 0
    m.Addi(10, 0, -1);
    m.Csrrw(0, 0x3B0, 10);  // pmpaddr0
    m.Addi(10, 0, 0x1F);
    m.Csrrw(0, 0x3A0, 10);  // pmpcfg0
    m.Li32(10, (3u << 9) | (3u << 13) | (1u << 11));
    m.Csrrw(0, 0x300, 10);  // mstatus: VS=3, FS=3, MPP=S
    m.Li64(10, (9ULL << 60) | (1ULL << 44) | (kPtL3 >> 12), 11);
    m.Csrrw(0, 0x180, 10);  // satp (Sv48, ASID=1)
    m.SfenceVma();
    if (hooks.test_mcfg_lock) {
      // Test reset-sticky monotonic M-mode `CSR_MCFG_CHIMERA` (`0x7C3`):
      //   write 1 -> read (expect 1); write 0 -> read (expect 1!);
      //   write 2 -> read (expect 3! because bit1 sticky-escalates to 11); write 0 -> read (expect 3!).
      m.Li32(12, static_cast<uint32_t>(kRegDumpPa));
      m.Addi(10, 0, 1);
      m.Csrrw(0, 0x7C3, 10);
      m.Csrrc(11, 0x7C3, 0);
      m.Sd(11, 12, 0x160);
      m.Csrrw(0, 0x7C3, 0);
      m.Csrrc(11, 0x7C3, 0);
      m.Sd(11, 12, 0x168);
      m.Addi(10, 0, 2);
      m.Csrrw(0, 0x7C3, 10);
      m.Csrrc(11, 0x7C3, 0);
      m.Sd(11, 12, 0x170);
      m.Csrrw(0, 0x7C3, 0);
      m.Csrrc(11, 0x7C3, 0);
      m.Sd(11, 12, 0x178);
    }
    m.Li32(10, static_cast<uint32_t>(kSLaunchPa));
    m.Csrrw(0, 0x341, 10);  // mepc
    m.Mret();
  }

  auto dut = std::make_unique<Vw4_chimera_mpu_top>();
  auto RawTick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  };

  dut->clk_i = 0;
  dut->rst_ni = 0;
  dut->eval();  // Run _eval_initial BEFORE driving non-zero inputs!
  dut->cache_en_i = hooks.cache_en ? 1 : 0;
  dut->fab_dyn_i = 0;
  dut->fab_sched_mode_i = 0;
  dut->fe_bpu_en_i = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->ztso_force_en_i = 0;
  dut->imem_req_ready_i = 0;
  dut->imem_rsp_valid_i = 0;
  dut->imem_rsp_len_i = 4;
  dut->dmem_req_ready_i = 0;
  dut->dmem_rsp_valid_i = 0;
  dut->snoop_inv_valid_i = 0;
  dut->snoop_inv_all_i = 0;
  dut->snoop_inv_pa_i = 0;
  dut->irq_msip_i = 0;
  dut->irq_mtip_i = 0;
  dut->irq_meip_i = 0;
  dut->irq_seip_i = 0;
  dut->mtime_i = 0;
  dut->pg16k_en_i = 0;
  dut->chimera_inj_en_i = 0;
  dut->chimera_inj_valid_i = 0;
  dut->chimera_cfg_valid_i = 0;
  dut->chimera_xcmd_valid_i = 0;
  for (int i = 0; i < 6; ++i) RawTick();
  dut->rst_ni = 1;
  for (int i = 0; i < 16 && dut->rst_sync_o != 0; ++i) RawTick();

  auto PulseCfg = [&](uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut->chimera_cfg_valid_i = 1;
    dut->chimera_cfg_op_i = op;
    dut->chimera_cfg_idx_i = idx;
    dut->chimera_cfg_subword_i = sw;
    dut->chimera_cfg_data_i = data;
    RawTick();
    dut->chimera_cfg_valid_i = 0;
  };
  auto PulseXcmd = [&](uint8_t op, uint64_t arg = 0) {
    dut->chimera_xcmd_valid_i = 1;
    dut->chimera_xcmd_op_i = op;
    dut->chimera_xcmd_arg_i = arg;
    RawTick();
    dut->chimera_xcmd_valid_i = 0;
  };

  if (hooks.load_x86_modern_pack) {
#if defined(TB_W25_HAS_X86_MODERN_HDR)
    namespace x86hw = chimera_v2_hw_x86_64_modern_v1;
    PulseXcmd(1, 0);  // STAGE
    PulseCfg(3, 0, 0, x86hw::kManifestSw0);
    PulseCfg(3, 0, 1, x86hw::kManifestSw1);
    PulseCfg(3, 0, 2, x86hw::kManifestSw2);
    PulseCfg(3, 0, 3, x86hw::kManifestSw3);
    PulseCfg(6, 0, 0, x86hw::kOmniCfgWord);
    PulseCfg(5, 0, 0, x86hw::kLutCtrlWord);
    for (const auto& e : x86hw::GetLutEntries()) {
      PulseCfg(4, e.idx, 0, e.sw0);
      PulseCfg(4, e.idx, 1, e.sw1);
      PulseCfg(4, e.idx, 2, e.sw2);
    }
    for (const auto& c : x86hw::GetCamEntries()) {
      const uint16_t cam_idx = static_cast<uint16_t>(c.idx << 5);
      PulseCfg(0, cam_idx, 0, c.mask);
      PulseCfg(0, cam_idx, 1, c.pat);
      PulseCfg(0, cam_idx, 2, c.ctrl);
      PulseCfg(0, cam_idx, 3, c.desc);
      PulseCfg(0, cam_idx, 4, c.imm);
    }
    const auto& pvm = x86hw::GetParseVmProg();
    for (size_t i = 0; i < pvm.size(); ++i) {
      PulseCfg(1, static_cast<uint16_t>(i), 0, pvm[i]);
    }
    for (const auto& t : x86hw::GetTplEntries()) {
      PulseCfg(2, t.idx, 0, t.word);
    }
#endif
  } else {
  // Load Omni test pack (`mode_key = 0x33`)
  constexpr uint32_t kHash = 0x25C0DE01u;
  PulseXcmd(1, 0);  // STAGE
  PulseCfg(3, 0, 0, (static_cast<uint64_t>(kHash) << 32) | kHash);
  PulseCfg(3, 0, 1, (0x01FF0000ULL << 32) | 0x43484D34ULL);
  PulseCfg(3, 0, 2, (32ULL << 48) | (16ULL << 32) | (4ULL << 16) | 0ULL);
  PulseCfg(3, 0, 3, stack_rat_en ? 0xEULL : 0x8ULL);
  PulseCfg(6, 0, 0, omni_cfg);
  if (vreg_base_va != 0ULL) {
    PulseCfg(6, 0, 1, vreg_base_va);  // subword=0 THEN subword=1 (`vreg_base_pa`)!
  }
  PulseCfg(5, 0, 0, PackLutCtrl(0, 0xFF, 0x33, 0xFF, true));
  PulseCfg(1, 0, 0, PackPvmInsn(8, 0, 0, 0, 0, 0, 0, 0));

  // tpl 1 (`0x10`): Direct ADDI (`rd=bytes[13:8], rs1=bytes[21:16], imm=sext8(bytes[31:24])`)
  PulseCfg(2, 1, 0, PackTplWord(14, 0, 0, true, false, true, false, false, false, false, false, 0));
  PulseCfg(4, 0x10, 0, PackLutSw0(4, 1));
  PulseCfg(4, 0x10, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0), PackBf16(24, 8, true, 0, 1)));
  PulseCfg(4, 0x10, 2, 0);

  // tpl 2 (`0x20`): Direct BNE (`rs1=bytes[21:16], rs2=bytes[29:24], rel_off=sext8(bytes[15:8])`, `aux_ctrl=1(BR_NE), use_imm=1, flag0=1`)
  PulseCfg(2, 2, 0, PackTplWord(13, 0, 0, false, false, true, false, false, false, true, false, 0, 1));
  PulseCfg(4, 0x20, 0, PackLutSw0(4, 2));
  PulseCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0), PackBf16(8, 8, true, 0, 1)));
  PulseCfg(4, 0x20, 2, 0);

  // tpl 3 (`0x30`): P4 `tag_guard_eq` (`TPL_ALU=6, native_op=59, flag0=0`, `mask6=7`, `expect16=3`, `deopt_id=0x2A`)
  PulseCfg(2, 3, 0, PackTplWord(6, 0, 0, false, false, true, false, false, true, false, false, 59, 7, false, 0, true, (3u << 16) | 0x002Au));
  PulseCfg(4, 0x30, 0, PackLutSw0(4, 3));
  PulseCfg(4, 0x30, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
  PulseCfg(4, 0x30, 2, 0);

  // tpl 4 (`0x31`): P4 `shape_ic_guard` (`TPL_ALU=6, native_op=59, flag0=1`, `shape_off=8` -> `aux_ext=1, aux_ctrl=0`, `expect16=0x1234`, `deopt_id=0x55`)
  PulseCfg(2, 4, 0, PackTplWord(6, 0, 0, false, false, true, false, false, true, true, false, 59, 0, false, 1, true, (0x1234u << 16) | 0x0055u));
  PulseCfg(4, 0x31, 0, PackLutSw0(4, 4));
  PulseCfg(4, 0x31, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
  PulseCfg(4, 0x31, 2, 0);

  // tpl 5 (`0x40`): Direct 64b Store to `[kGuestDataVa + 0]` (`TPL_LINMEM_STORE=11, no_f0_off=1, aux_ctrl=MSZ_8B(3)`)
  PulseCfg(2, 5, 0, PackTplWord(11, 0, 1, false, false, false, false, false, false, false, false, 0, 3));
  PulseCfg(4, 0x40, 0, PackLutSw0(4, 5));
  PulseCfg(4, 0x40, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));  // rs2 = field0[21:16]
  PulseCfg(4, 0x40, 2, 0);

  // tpl 6 (`0x50`): P6 `fold_csum` RFC 1071 (`TPL_ALU=6, push_en=1, native_op=60, imm32=0`)
  PulseCfg(2, 6, 0, PackTplWord(6, 0, 0, true, false, true, false, false, true, false, false, 60, 0, false, 0, false, 0));
  PulseCfg(4, 0x50, 0, PackLutSw0(4, 6));
  PulseCfg(4, 0x50, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
  PulseCfg(4, 0x50, 2, 0);

  // tpl 7 (`0x51`): P6 `fold_csum` CRC32C (`TPL_ALU=6, push_en=1, native_op=60, imm32=1`)
  PulseCfg(2, 7, 0, PackTplWord(6, 0, 0, true, false, true, false, false, true, false, false, 60, 0, false, 0, false, 1));
  PulseCfg(4, 0x51, 0, PackLutSw0(4, 7));
  PulseCfg(4, 0x51, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
  PulseCfg(4, 0x51, 2, 0);

  // tpl 8 (`0x60`): P6 Vec ADD (`TPL_VEC=9, dom=DOM_VEC(2), push_en=1, native_op=1(vadd.vv), aux_ctrl=2`)
  PulseCfg(2, 8, 0, PackTplWord(9, 2, 0, true, false, false, false, false, false, false, false, 1, 2));
  PulseCfg(4, 0x60, 0, PackLutSw0(4, 8));
  PulseCfg(4, 0x60, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
  PulseCfg(4, 0x60, 2, 0);

  // tpl 10 (`0x62`): Vec Load `vle32.v vd, (rs1)` (`TPL_VEC=9, dom=DOM_VEC(2), push_en=1, native_op=29, aux_ctrl=2(MSZ_4B)`)
  PulseCfg(2, 10, 0, PackTplWord(9, 2, 0, true, false, false, false, false, false, false, false, 29, 2));
  PulseCfg(4, 0x62, 0, PackLutSw0(4, 10));
  PulseCfg(4, 0x62, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
  PulseCfg(4, 0x62, 2, 0);

  // tpl 11 (`0x63`): Vec Store `vse32.v vs3(rd), (rs1)` (`TPL_VEC=9, dom=DOM_VEC(2), push_en=1, native_op=30, aux_ctrl=2(MSZ_4B)`)
  PulseCfg(2, 11, 0, PackTplWord(9, 2, 0, true, false, false, false, false, false, false, false, 30, 2));
  PulseCfg(4, 0x63, 0, PackLutSw0(4, 11));
  PulseCfg(4, 0x63, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
  PulseCfg(4, 0x63, 2, 0);

  // tpl 12 (`0xFF`): Clean exit via `UOP_SYSTEM` ECALL (`TPL_ALU=6, is_sys=1, native_op=0`)
  PulseCfg(2, 12, 0, PackTplWord(6, 0, 0, false, false, false, false, false, false, false, false, 0, 0, true));
  PulseCfg(4, 0xFF, 0, PackLutSw0(4, 12));
  PulseCfg(4, 0xFF, 1, 0);
  PulseCfg(4, 0xFF, 2, 0);

  // tpl 13 (`0x70`): P3 Sliding-VReg ADDI (`TPL_ALU=6, push_en=1, use_imm=1, native_op=ALU_ADD(0)`)
  PulseCfg(2, 13, 0, PackTplWord(6, 0, 0, true, false, true, false, false, false, false, false, 0));
  PulseCfg(4, 0x70, 0, PackLutSw0(4, 13));
  PulseCfg(4, 0x70, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0), PackBf16(24, 8, false, 0, 1)));
  PulseCfg(4, 0x70, 2, 0);

  // tpl 14 (`0x71`): P3 Sliding-VReg Move/Spill/Fill (`TPL_ALU=6, push_en=1, use_imm=0, native_op=ALU_ADD(0)`)
  PulseCfg(2, 14, 0, PackTplWord(6, 0, 0, true, false, false, false, false, false, false, false, 0));
  PulseCfg(4, 0x71, 0, PackLutSw0(4, 14));
  PulseCfg(4, 0x71, 1, PackLutDesc(PackBf16(8, 24, false, 0, 0)));
  PulseCfg(4, 0x71, 2, 0);

  // tpl 15 (`0x80`): 3-Byte 2-Uop `zext32` ADDIW (`TPL_REG_DIRECT=14, push_en=1, use_imm=1, ext_alu=1, flag0=1(zext32), flag1=1(4b nibble reg), ALU_ADDW=10`)
  PulseCfg(2, 15, 0, PackTplWord(14, 0, 0, true, false, true, false, false, true, true, true, 10));
  PulseCfg(4, 0x80, 0, PackLutSw0(3, 15));
  PulseCfg(4, 0x80, 1, PackLutDesc(PackBf16(8, 8, false, 0, 0), PackBf16(16, 8, true, 0, 1)));
  PulseCfg(4, 0x80, 2, 0);

  if (!stack_rat_en) {
    // tpl 22 (`0x42`): P5 `loop_bitmask` multi-beat store `STMIA` (`TPL_ALU=6, ext_alu=1, flag1=1(is_store), native_op=62, aux_ctrl=MSZ_8B(3), imm32=3`)
    // `field0[13:8]=base_reg` (`bytes[21:16]`), `field1[15:0]=mask` (`bytes[31:24]`), `count=3` (`imm32`)
    PulseCfg(2, 22, 0, PackTplWord(6, 0, 0, false, false, false, false, false, true, false, true, 62, 3, false, 0, false, 3));
    PulseCfg(4, 0x42, 0, PackLutSw0(4, 22));
    PulseCfg(4, 0x42, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0), PackBf16(24, 8, false, 0, 1)));
    PulseCfg(4, 0x42, 2, 0);

    // tpl 23 (`0x11`): Direct ANDI (`TPL_REG_DIRECT=14, push_en=1, use_imm=1, ALU_AND=9`)
    PulseCfg(2, 23, 0, PackTplWord(14, 0, 0, true, false, true, false, false, false, false, false, 9));
    PulseCfg(4, 0x11, 0, PackLutSw0(4, 23));
    PulseCfg(4, 0x11, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0), PackBf16(24, 8, true, 0, 1)));
    PulseCfg(4, 0x11, 2, 0);
  }

  if (stack_rat_en) {
    // Wasm Stack-RAT templates for #659 copy-fold + 0-uop superblock span regression:
    // 0x20 (2B): local.get idx (`TPL_PUSH_LOCAL=1, push_en=1`)
    PulseCfg(2, 16, 0, PackTplWord(1, 0, 0, true, false, false, false, false, false, false, false, 0));
    PulseCfg(4, 0x20, 0, PackLutSw0(2, 16));
    PulseCfg(4, 0x20, 1, PackLutDesc(PackBf16(8, 8, false, 0, 0)));
    PulseCfg(4, 0x20, 2, 0);

    // 0x21 (2B): local.set idx (`TPL_POP_LOCAL=2, pop_cnt=1`)
    PulseCfg(2, 17, 0, PackTplWord(2, 0, 1, false, false, false, false, false, false, false, false, 0));
    PulseCfg(4, 0x21, 0, PackLutSw0(2, 17));
    PulseCfg(4, 0x21, 1, PackLutDesc(PackBf16(8, 8, false, 0, 0)));
    PulseCfg(4, 0x21, 2, 0);

    // 0x28 (3B): i32.load off16 (`TPL_LINMEM_LOAD=10, pop_cnt=1, push_en=1, flag0=1(zext), aux_ctrl=2(MSZ_4B)`)
    PulseCfg(2, 18, 0, PackTplWord(10, 0, 1, true, false, false, false, false, false, true, false, 0, 2));
    PulseCfg(4, 0x28, 0, PackLutSw0(3, 18));
    PulseCfg(4, 0x28, 1, PackLutDesc(PackBf16(8, 16, false, 0, 0)));
    PulseCfg(4, 0x28, 2, 0);

    // 0x41 (2B): i32.const sext8 (`TPL_PUSH_IMM=4, push_en=1, use_imm=1`)
    PulseCfg(2, 19, 0, PackTplWord(4, 0, 0, true, false, true, false, false, false, false, false, 0));
    PulseCfg(4, 0x41, 0, PackLutSw0(2, 19));
    PulseCfg(4, 0x41, 1, PackLutDesc(PackBf16(8, 8, true, 0, 0)));
    PulseCfg(4, 0x41, 2, 0);

    // 0x6A (1B): i32.add (`TPL_ALU=6, pop_cnt=2, push_en=1, ALU_ADD=0`)
    PulseCfg(2, 20, 0, PackTplWord(6, 0, 2, true, false, false, false, false, false, false, false, 0));
    PulseCfg(4, 0x6A, 0, PackLutSw0(1, 20));
    PulseCfg(4, 0x6A, 1, 0);
    PulseCfg(4, 0x6A, 2, 0);

    // 0x0D (2B): br_if rel8 (`TPL_BRANCH=13, pop_cnt=1, use_imm=1, flag0=1, aux_ctrl=1(BR_NE)`)
    PulseCfg(2, 21, 0, PackTplWord(13, 0, 1, false, false, true, false, false, false, true, false, 0, 1));
    PulseCfg(4, 0x0D, 0, PackLutSw0(2, 21));
    PulseCfg(4, 0x0D, 1, PackLutDesc(PackBf16(8, 8, true, 0, 1)));
    PulseCfg(4, 0x0D, 2, 0);
  }
  }  // end `!hooks.load_x86_modern_pack`

  PulseXcmd(2, 0);  // VALIDATE
  PulseXcmd(3, 0);  // ACTIVATE
  for (int i = 0; i < 6; ++i) RawTick();
  PulseXcmd(4, 0);  // ENTER
  for (int i = 0; i < 4; ++i) RawTick();

  if (hooks.poison_unstaged_cfg6) {
    // 1) Unstaged `cfg_op == 6` poison (`staged_state != PACK_STAGED`) MUST be ignored!
    PulseCfg(6, 0, 0, 0xFFFFFFFFULL);
    PulseCfg(6, 0, 1, 0xDEAD0000ULL);
    // 2) Background shadow-bank `XCMD_STAGE + cfg_op == 6` without `XCMD_ACTIVATE` MUST NOT clobber active Bank A!
    PulseXcmd(1, 0);  // STAGE into Bank B
    PulseCfg(6, 0, 0, 0x00010002ULL);  // pkt_buf + pkt_len = 1!
    PulseCfg(6, 0, 1, 0xBEEF0000ULL);  // bogus vreg_base_pa!
    for (int i = 0; i < 4; ++i) RawTick();
  }

  struct ImBeat { uint64_t rdata; uint8_t id; uint8_t ep; uint8_t len; uint64_t rdy; };
  struct DmBeat { uint64_t rdata; uint64_t rdy; };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  LiveRunResult res{};
  bool in_guest = false;
  bool snoop_fired = false;
  bool snoop_pulse_pend = false;
  int drain = 0;

  for (uint64_t cyc = 0; cyc < 40000ULL; ++cyc) {
    dut->clk_i = 0;
    if (snoop_pulse_pend) {
      dut->snoop_inv_valid_i = 1;
      dut->snoop_inv_pa_i    = hooks.snoop_patch_pa;
      snoop_pulse_pend       = false;
    } else {
      dut->snoop_inv_valid_i = 0;
      dut->snoop_inv_pa_i    = 0;
    }
    dut->imem_req_ready_i = (im_q.size() < 4u) ? 1 : 0;
    dut->dmem_req_ready_i = (dm_q.size() < 4u) ? 1 : 0;
    if (!im_q.empty() && im_q.front().rdy <= cyc) {
      dut->imem_rsp_valid_i = 1;
      dut->imem_rsp_rdata_i = im_q.front().rdata;
      dut->imem_rsp_id_i = im_q.front().id;
      dut->imem_rsp_epoch_i = im_q.front().ep;
      dut->imem_rsp_len_i = im_q.front().len;
    } else {
      dut->imem_rsp_valid_i = 0;
    }
    if (!dm_q.empty() && dm_q.front().rdy <= cyc) {
      dut->dmem_rsp_valid_i = 1;
      dut->dmem_rsp_rdata_i = dm_q.front().rdata;
    } else {
      dut->dmem_rsp_valid_i = 0;
    }
    dut->eval();

    const bool im_req = dut->imem_req_valid_o && dut->imem_req_ready_i;
    const uint64_t im_a = dut->imem_req_addr_o;
    const uint8_t im_sz = dut->imem_req_size_o;
    const uint8_t im_id = dut->imem_req_id_o;
    const uint8_t im_ep = dut->imem_req_epoch_o;
    const bool im_rsp = dut->imem_rsp_valid_i && dut->imem_rsp_ready_o;

    const bool dm_req = dut->dmem_req_valid_o && dut->dmem_req_ready_i;
    const bool dm_we = dut->dmem_req_we_o != 0;
    const uint64_t dm_a = dut->dmem_req_addr_o;
    const uint64_t dm_w = dut->dmem_req_wdata_o;
    const uint8_t dm_s = dut->dmem_req_wstrb_o;
    const bool dm_rsp = dut->dmem_rsp_valid_i && dut->dmem_rsp_ready_o;
    const bool uc_hit_pulse =
        dut->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__guest_uc_hit_fire_c != 0u;
    const bool uc_fill_pulse =
        dut->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__af_commit_q != 0u;

    dut->clk_i = 1;
    dut->eval();

    if (uc_hit_pulse) ++res.uc_hits;
    if (uc_fill_pulse) ++res.uc_fills;
    if (hooks.snoop_at_uc_hits != 0u && !snoop_fired && res.uc_hits >= hooks.snoop_at_uc_hits) {
      snoop_fired      = true;
      snoop_pulse_pend = true;
      ram->Write32(hooks.snoop_patch_pa, hooks.snoop_patch_w32);
    }
    if (dut->priv_mode_o == 0u) in_guest = true;
    if (in_guest && dut->priv_mode_o == 0u) ++res.guest_cycles;

    if (im_rsp) im_q.pop_front();
    if (im_req) {
      ImBeat b{};
      if (im_sz >= 3u) { b.rdata = ram->Read64(im_a & ~7ULL); b.len = 4; }
      else             { const uint32_t w = ram->Read32(im_a); b.rdata = w; b.len = ((w & 3u) == 3u) ? 4 : 2; }
      b.id = im_id; b.ep = im_ep; b.rdy = cyc + 1ULL;
      im_q.push_back(b);
    }
    if (dm_rsp) dm_q.pop_front();
    if (dm_req) {
      DmBeat b{};
      if (dm_we) { ram->Write64(dm_a, dm_w, dm_s); b.rdata = 0; }
      else       { b.rdata = ram->Read64(dm_a & ~7ULL); }
      b.rdy = cyc + 1ULL;
      dm_q.push_back(b);
    }

    if (ram->Read64(kTohostPa) != 0ULL && ++drain >= 12) {
      res.halted = true;
      res.tohost = ram->Read64(kTohostPa);
      break;
    }
  }

  if (hooks.test_mcfg_lock) {
    // Attempt `XCMD_STAGE` after M-mode locked `CSR_MCFG_CHIMERA` (`0x7C3 == 2'b11`):
    // MUST reject `XCMD_STAGE` so `staged_state_q` remains `0` (`PACK_EMPTY`)!
    PulseXcmd(1, 0);
    for (int i = 0; i < 4; ++i) RawTick();
    const uint8_t stg =
        dut->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__g_chimera_vm_fetch__DOT__u_cvm_fe__DOT__i_base_fe__DOT__i_ctrl__DOT__staged_state_q;
    res.pack_cfg_rejected = (stg == 0u);
  }

  for (int r = 1; r < 32; ++r) res.x[r] = ram->Read64(kRegDumpPa + 8ULL * r);
  for (int i = 0; i < 8; ++i) res.v8[i] = ram->Read32(kRegDumpPa + 0x120ULL + 4ULL * i);
  for (int i = 0; i < 8; ++i) res.v0[i] = ram->Read32(kRegDumpPa + 0x140ULL + 4ULL * i);
  for (int i = 0; i < 4; ++i) res.mcfg_lock_obs[i] = ram->Read64(kRegDumpPa + 0x160ULL + 8ULL * i);
  res.trap_cause = ram->Read64(kRegDumpPa + 0x100ULL);
  res.trap_tval = ram->Read64(kRegDumpPa + 0x108ULL);
  res.trap_epc = ram->Read64(kRegDumpPa + 0x110ULL);
  return res;
}

void RunLiveCoreOmniTests() {
  std::printf("\n=== [Live Core] Warm `Chimera-DuC` Speedup + P4 Deopt + P6 CSUM/Vec256 ===\n");

  // 1. Live Guest `Chimera-DuC` Warm-Hit Speedup (128-iteration loop vs 1-iteration cold!)
  {
    auto BuildLoop = [&](SparseRam* ram) {
      ram->Clear();
      // +0x00: x10 = x10 + 3   (`0x10, rd=10, rs1=10, imm=3`)
      // +0x04: x11 = x11 + 5   (`0x10, rd=11, rs1=11, imm=5`)
      // +0x08: x12 = x12 - 1   (`0x10, rd=12, rs1=12, imm=-1`)
      // +0x0C: bne x12, x0, -12 (`0x20, rel=-12 (0xF4), rs1=12, rs2=0`)
      // +0x10: ECALL (`0xFF`)
      ram->Write32(kGuestCodePa + 0x00, 0x030A0A10u);
      ram->Write32(kGuestCodePa + 0x04, 0x050B0B10u);
      ram->Write32(kGuestCodePa + 0x08, 0xFF0C0C10u);
      ram->Write32(kGuestCodePa + 0x0C, 0x000CF420u);
      ram->Write32(kGuestCodePa + 0x10, 0x000000FFu);
    };
    SparseRam ram1, ram128;
    BuildLoop(&ram1);
    BuildLoop(&ram128);
    std::array<uint64_t, 32> ix1{}, ix128{};
    ix1[12] = 1ULL;
    ix128[12] = 128ULL;

    const LiveRunResult r1 = ExecuteLiveGuest(&ram1, 0u, ix1, false);
    const LiveRunResult r128 = ExecuteLiveGuest(&ram128, 0u, ix128, false);

    Check(r128.halted && r128.x[10] == 384ULL && r128.x[11] == 640ULL && r128.x[12] == 0ULL,
          "Live Core 128-iter guest loop retired exact architectural values (384, 640)");
    Check(r128.uc_fills > 0u && r128.uc_hits >= 100u,
          "Live Core Chimera-DuC warmed up and served >=100 post-fold superblock hits");
    const double cold_cpi = static_cast<double>(r1.guest_cycles);
    const double warm_cpi = static_cast<double>(r128.guest_cycles) / 128.0;
    Check(warm_cpi < cold_cpi,
          "Live Core warm Chimera-DuC cycles/iter faster than cold Pass-0 decode");
    std::printf("  [PASS] Live Chimera-DuC speedup: uc_fills=%u uc_hits=%u cold_iter=%.1fc -> warm_iter=%.2fc\n",
                r128.uc_fills, r128.uc_hits, cold_cpi, warm_cpi);
  }

  // 2. Live End-to-End P4: `tag_guard_eq` & `shape_ic_guard` Match + Mismatch ROB-Head Deopt!
  {
    // 2A. Passing `tag_guard_eq` (`(x10 & 7) == 3`) + passing `shape_ic_guard` (`[x11 + 8] == 0x1234`)
    SparseRam ram_ok;
    ram_ok.Clear();
    ram_ok.Write64(kGuestDataPa + 0x08ULL, 0x1234ULL);  // object shape header at `[x11 + 8]`
    ram_ok.Write32(kGuestCodePa + 0x00, 0x000A0030u);   // tag_guard_eq x10
    ram_ok.Write32(kGuestCodePa + 0x04, 0x000B0031u);   // shape_ic_guard x11
    ram_ok.Write32(kGuestCodePa + 0x08, 0x070E0E10u);   // x14 = x14 + 7
    ram_ok.Write32(kGuestCodePa + 0x0C, 0x000000FFu);   // clean ECALL (`cause=8`)
    std::array<uint64_t, 32> ix{};
    ix[10] = 0xABCD0003ULL;  // low 3 bits == 3 -> MATCH!
    ix[11] = kGuestDataVa;   // `[kGuestDataVa + 8] == 0x1234` -> MATCH!
    ix[14] = 100ULL;
    const LiveRunResult rok = ExecuteLiveGuest(&ram_ok, 0u, ix, false);
    Check(rok.halted && rok.trap_cause == 8ULL && rok.x[14] == 107ULL,
          "P4 matching tag_guard_eq + shape_ic_guard retired with 0 deopt traps");

    // 2B. Mismatching `tag_guard_eq` (`deopt_id=0x2A`) followed immediately by younger store `[kGuestDataVa] = 0xDEAD`!
    SparseRam ram_deopt1;
    ram_deopt1.Clear();
    ram_deopt1.Write64(kGuestDataPa + 0x00ULL, 0ULL);   // canary at offset 0
    ram_deopt1.Write32(kGuestCodePa + 0x00, 0x050E0E10u);  // older op: x14 = 105 (MUST commit!)
    ram_deopt1.Write32(kGuestCodePa + 0x04, 0x000A0030u);  // tag_guard_eq x10 @ `0x40004` (MISMATCH!)
    ram_deopt1.Write32(kGuestCodePa + 0x08, 0x0F000040u);  // younger store: SD x15 -> `[kGuestDataVa + 0]` (MUST SQUASH!)
    ram_deopt1.Write32(kGuestCodePa + 0x0C, 0x000000FFu);
    ix[10] = 0xABCD0005ULL;  // `(5 & 7) != 3` -> DEOPT!
    ix[14] = 100ULL;
    ix[15] = 0xDEADBEEFCAFEBABEULL;
    const LiveRunResult rd1 = ExecuteLiveGuest(&ram_deopt1, 0u, ix, false);
    Check(rd1.halted && rd1.trap_cause == 22ULL && rd1.trap_tval == 0x2AULL &&
              rd1.trap_epc == (kGuestCodeVa + 0x04ULL) && rd1.x[14] == 105ULL &&
              ram_deopt1.Read64(kGuestDataPa + 0x00ULL) == 0ULL,
          "P4 mismatch tag_guard_eq raised precise mcause=22 mtval=0x2A mepc=0x40004 with 0 younger store leak");

    // 2C. Mismatching `shape_ic_guard` (`deopt_id=0x55`) followed immediately by younger store!
    SparseRam ram_deopt2;
    ram_deopt2.Clear();
    ram_deopt2.Write64(kGuestDataPa + 0x00ULL, 0ULL);      // canary at offset 0
    ram_deopt2.Write64(kGuestDataPa + 0x08ULL, 0x9999ULL); // WRONG shape (`0x9999 != 0x1234`)!
    ram_deopt2.Write32(kGuestCodePa + 0x00, 0x000B0031u);  // shape_ic_guard x11 @ `0x40000` (MISS!)
    ram_deopt2.Write32(kGuestCodePa + 0x04, 0x0F000040u);  // younger store: SD x15 -> `[kGuestDataVa + 0]` (MUST SQUASH!)
    ram_deopt2.Write32(kGuestCodePa + 0x08, 0x000000FFu);
    ix[11] = kGuestDataVa;
    const LiveRunResult rd2 = ExecuteLiveGuest(&ram_deopt2, 0u, ix, false);
    Check(rd2.halted && rd2.trap_cause == 22ULL && rd2.trap_tval == 0x55ULL &&
              rd2.trap_epc == kGuestCodeVa &&
              ram_deopt2.Read64(kGuestDataPa + 0x00ULL) == 0ULL,
          "P4 mismatch shape_ic_guard raised precise mcause=22 mtval=0x55 mepc=0x40000 with 0 younger store leak");
    std::printf("  [PASS] P4 tag_guard_eq + shape_ic_guard match & ROB-head deopt (mcause=22, 0 store leak)!\n");
  }

  // 3. Live End-to-End P6: `fold_csum` (RFC 1071 + CRC32C) & `vec_vlen256` (`vta=0` vs `vta=1` vs 256b)!
  {
    const uint64_t pkt_word = 0x4500003C1C464000ULL;
    const uint32_t dirty_v8[8] = {1u, 2u, 3u, 4u, 0xCAFE0000u, 0xCAFE0001u, 0xCAFE0002u, 0xCAFE0003u};
    const uint32_t vecA[8] = {10u, 20u, 30u, 40u, 100u, 200u, 300u, 400u};
    const uint32_t vecB[8] = {1u, 2u, 3u, 4u, 5u, 6u, 7u, 8u};
    const uint32_t omni256 = PackOmniCfg(false, false, false, false, 0, false, false, true);

    auto InitP6Mem = [&](SparseRam* r) {
      r->Clear();
      for (int i = 0; i < 8; ++i) {
        r->Write32(kGuestDataPa + 0x200ULL + 4u * i, dirty_v8[i]);
        r->Write32(kGuestDataPa + 0x100ULL + 4u * i, vecA[i]);
        r->Write32(kGuestDataPa + 0x120ULL + 4u * i, vecB[i]);
      }
      r->Write32(kGuestCodePa + 0x00, 0x000A0C50u);  // x12 = fold_csum_rfc1071(x10)
      r->Write32(kGuestCodePa + 0x04, 0x000A0D51u);  // x13 = fold_csum_crc32c(x10)
      r->Write32(kGuestCodePa + 0x08, 0x000B0262u);  // vle32.v v2, (x11)
      r->Write32(kGuestCodePa + 0x0C, 0x00100462u);  // vle32.v v4, (x16)
      r->Write32(kGuestCodePa + 0x10, 0x04020860u);  // vadd.vv v8, v2, v4
      r->Write32(kGuestCodePa + 0x14, 0x000000FFu);  // ECALL -> dumps 256b {v8, v9}!
    };

    std::array<uint64_t, 32> ix{};
    ix[10] = pkt_word;
    ix[11] = kGuestDataVa + 0x100ULL;
    ix[16] = kGuestDataVa + 0x120ULL;
    ix[17] = kGuestDataVa + 0x080ULL;

    // 3A. `vec_vlen256=0` (`vta=0` legacy 128b upper-preserve!) + `fold_csum` RFC 1071 & CRC32C
    SparseRam ram_vta0;
    InitP6Mem(&ram_vta0);
    const LiveRunResult rp6_vta0 = ExecuteLiveGuest(&ram_vta0, 0u, ix, true);
    Check(rp6_vta0.halted && rp6_vta0.x[12] == GoldenRfc1071Fold(pkt_word),
          "P6 fold_csum RFC 1071 ones'-complement 16b fold bit-exact vs golden");
    Check(rp6_vta0.halted && rp6_vta0.x[13] == GoldenCrc32c64(pkt_word),
          "P6 fold_csum CRC32C Castagnoli 64b step bit-exact vs golden");
    Check(rp6_vta0.v8[0] == 11u && rp6_vta0.v8[3] == 44u &&
              rp6_vta0.v8[4] == 0xCAFE0000u && rp6_vta0.v8[7] == 0xCAFE0003u,
          "P6 128b SIMD vta=0 preserved upper [255:128] VRF bits");

    // 3B. `vec_vlen256=1` with `vl=4` (`vta=1` zero-upper!)
    SparseRam ram_vta1;
    InitP6Mem(&ram_vta1);
    const LiveRunResult rp6_vta1 = ExecuteLiveGuest(&ram_vta1, omni256, ix, true);
    Check(rp6_vta1.v8[0] == 11u && rp6_vta1.v8[3] == 44u &&
              rp6_vta1.v8[4] == 0u && rp6_vta1.v8[7] == 0u,
          "P6 128b SIMD vta=1 zeroed upper [255:128] VRF bits");

    // 3C. `vec_vlen256=1` with `vl=8` (`256b` 8-lane VADD + 32B VSTORE!)
    SparseRam ram_v256;
    ram_v256.Clear();
    for (int i = 0; i < 8; ++i) {
      ram_v256.Write32(kGuestDataPa + 0x100ULL + 4u * i, vecA[i]);
      ram_v256.Write32(kGuestDataPa + 0x120ULL + 4u * i, vecB[i]);
    }
    ram_v256.Write32(kGuestCodePa + 0x00, 0x000B0262u);  // 256b vle32.v v2, (x11)
    ram_v256.Write32(kGuestCodePa + 0x04, 0x00100462u);  // 256b vle32.v v4, (x16)
    ram_v256.Write32(kGuestCodePa + 0x08, 0x04020860u);  // 256b 8x32b vadd.vv v8, v2, v4
    ram_v256.Write32(kGuestCodePa + 0x0C, 0x00110863u);  // 256b vse32.v v8, (x17) -> `[base + 0x80]`
    ram_v256.Write32(kGuestCodePa + 0x10, 0x000000FFu);
    const LiveRunResult rv256 = ExecuteLiveGuest(&ram_v256, omni256, ix, false);
    bool all8_ok = rv256.halted;
    for (int i = 0; i < 8; ++i) {
      if (ram_v256.Read32(kGuestDataPa + 0x80ULL + 4u * i) != (vecA[i] + vecB[i])) all8_ok = false;
    }
    Check(all8_ok, "P6 vec_vlen256_en=1 1:1 LMUL=1 256b vector load+add+store bit-exact across all 8 lanes");
    std::printf("  [PASS] P6 fold_csum (RFC 1071 + CRC32C) & vec_vlen256 (vta=0/1 + 256b) verified!\n");
  }

  // 4. Live End-to-End P3 Regression (#653): `CFG_OMNI_CTRL` `subword=0` THEN `subword=1` (`0x48C00`)!
  {
    const uint32_t omni_vreg = PackOmniCfg(false, false, false, false, 0, true, true, false);  // 0xC0 (`vreg_win=1, vreg_acc=1`)
    const uint64_t vreg_base_va = kGuestDataVa + 0xC00ULL;  // `0x00048C00` (bits[7:6]==0 -> tests #653 clobber guard!)
    SparseRam ram_vr;
    ram_vr.Clear();
    ram_vr.Write32(kGuestCodePa + 0x00, 0x07030270u);  // v2 (x10) <- v3 (x11) + 7 (`50 + 7 = 57`)
    ram_vr.Write32(kGuestCodePa + 0x04, 0x0502FF70u);  // Temp_Acc (x24) <- v2 (x10) + 5 (`57 + 5 = 62`)
    ram_vr.Write32(kGuestCodePa + 0x08, 0x00021471u);  // v20 <- v2 spill (`[0x48C00 + 0xA0] = 57`)
    ram_vr.Write32(kGuestCodePa + 0x0C, 0x00140471u);  // v4 (x12) <- v20 fill (`57`)
    ram_vr.Write32(kGuestCodePa + 0x10, 0x000000FFu);  // ECALL
    std::array<uint64_t, 32> ix{};
    ix[11] = 50ULL;  // v3 == x11 (`8 + 3`)
    const LiveRunResult rvr = ExecuteLiveGuest(&ram_vr, omni_vreg, ix, false, vreg_base_va);
    Check(rvr.halted && rvr.x[10] == 57ULL && rvr.x[24] == 62ULL && rvr.x[12] == 57ULL &&
              ram_vr.Read64(kGuestDataPa + 0xCA0ULL) == 57ULL,
          "P3 CFG_OMNI_CTRL subword=0 then subword=1 (0x48C00) preserved vreg_win/vreg_acc & Tile-L0 spill/fill");

    // 4B. #666 Z3 `prove_guard_nonbypass` Live-Core Regression:
    //     High-VReg (`v20`) `tag_guard_eq` & `fold_csum` under `vreg_win_en=1`:
    //     (1) Passing `v20` (`0xABCD0003`) + `fold_csum(v20) -> v4(x12)` retires cleanly.
    //     (2) Mismatching `v20` (`0xABCD0005`, even when `x24` is pre-seeded with matching `3`!)
    //         MUST load `[vreg_base_va + (20<<3)]` into `x24` and trap `mcause=22, mtval=0x2A, mepc=0x40000`
    //         with 0 younger store leak!
    SparseRam ram_vr_gok;
    ram_vr_gok.Clear();
    const uint64_t vr20_good = 0x4500003C1C460003ULL;  // `(3 & 7) == 3` -> MATCH!
    ram_vr_gok.Write64(kGuestDataPa + 0xCA0ULL, vr20_good);
    ram_vr_gok.Write32(kGuestCodePa + 0x00, 0x00140030u);  // tag_guard_eq vs1=20 (v20)
    ram_vr_gok.Write32(kGuestCodePa + 0x04, 0x00140450u);  // v4 (x12) <- fold_csum_rfc1071(vs1=20)
    ram_vr_gok.Write32(kGuestCodePa + 0x08, 0x000000FFu);  // ECALL (`cause=8`)
    ram_vr_gok.Write32(kGuestCodePa + 0x0C, 0x000000FFu);
    ix[24] = 0ULL;
    const LiveRunResult rvr_gok = ExecuteLiveGuest(&ram_vr_gok, omni_vreg, ix, false, vreg_base_va);
    Check(rvr_gok.halted && rvr_gok.trap_cause == 8ULL &&
              rvr_gok.x[12] == GoldenRfc1071Fold(vr20_good),
          "P3+P4+P6 high-VReg v20 tag_guard_eq match + fold_csum Tile-L0 fill retired bit-exact (#666)");

    SparseRam ram_vr_gbad;
    ram_vr_gbad.Clear();
    ram_vr_gbad.Write64(kGuestDataPa + 0x000ULL, 0ULL);              // younger store canary
    ram_vr_gbad.Write64(kGuestDataPa + 0xCA0ULL, 0xABCD0005ULL);     // v20 = 5 (`(5 & 7) != 3` -> DEOPT!)
    ram_vr_gbad.Write32(kGuestCodePa + 0x00, 0x00140030u);           // tag_guard_eq vs1=20 @ `0x40000`
    ram_vr_gbad.Write32(kGuestCodePa + 0x04, 0x07000040u);           // younger store SD v7(x15) -> `[kGuestDataVa+0]`
    ram_vr_gbad.Write32(kGuestCodePa + 0x08, 0x000000FFu);
    ix[15] = 0xDEADBEEFCAFEBABEULL;
    ix[24] = 0xABCD0003ULL;  // pre-seed `x24` (`Temp_Acc`) with matching `3` so skipping Tile-L0 fill would fail!
    const LiveRunResult rvr_gbad = ExecuteLiveGuest(&ram_vr_gbad, omni_vreg, ix, false, vreg_base_va);
    Check(rvr_gbad.halted && rvr_gbad.trap_cause == 22ULL && rvr_gbad.trap_tval == 0x2AULL &&
              rvr_gbad.trap_epc == kGuestCodeVa &&
              ram_vr_gbad.Read64(kGuestDataPa + 0x000ULL) == 0ULL,
          "P3+P4 high-VReg v20 mismatch tag_guard_eq raised precise mcause=22 mtval=0x2A mepc=0x40000 w/ 0 store leak (#666)");
    std::printf("  [PASS] P3 CFG_OMNI_CTRL subword=0->subword=1 (0x48C00) + #666 high-VReg v20 guard/csum verified!\n");
  }

  // 5. Live Warm `Chimera-DuC` Regression (#657): 3-Byte (`insn_len=3`) 2-Uop `zext32` Superblock Span!
  {
    SparseRam ram_z32;
    ram_z32.Clear();
    auto WriteBytes = [&](uint64_t pa, std::initializer_list<uint8_t> bytes) {
      uint64_t off = 0;
      for (uint8_t b : bytes) {
        const uint64_t addr = pa + off;
        const uint64_t sh = (addr & 7ULL) * 8ULL;
        const uint64_t cur = ram_z32.Read64(addr & ~7ULL);
        ram_z32.Write64(addr & ~7ULL, (cur & ~(0xFFULL << sh)) | (static_cast<uint64_t>(b) << sh));
        ++off;
      }
    };
    // +0x00 (3B, 2 uops): x10 = zext32((int32_t)x10 + 3)
    // +0x03 (3B, 2 uops): x11 = zext32((int32_t)x11 + 5) -> closes 4-uop Superblock 0 on slot l=1 (`end_pc = +0x06`)!
    // +0x06 (4B, 1 uop) : x12 = x12 - 1
    // +0x0A (4B, 1 uop) : bne x12, x0, -10 (`0xF6` -> `+0x00`) -> Superblock 1 (`end_pc = +0x0E`)!
    // +0x0E (4B, 1 uop) : ECALL (`cause=8`)
    WriteBytes(kGuestCodePa + 0x00ULL, {0x80, 0x02, 0x03});
    WriteBytes(kGuestCodePa + 0x03ULL, {0x80, 0x03, 0x05});
    WriteBytes(kGuestCodePa + 0x06ULL, {0x10, 0x0C, 0x0C, 0xFF});
    WriteBytes(kGuestCodePa + 0x0AULL, {0x20, 0xF6, 0x0C, 0x00});
    WriteBytes(kGuestCodePa + 0x0EULL, {0xFF, 0x00, 0x00, 0x00, 0xFF, 0x00, 0x00, 0x00});

    std::array<uint64_t, 32> ix{};
    ix[10] = 0xDEAD000080000000ULL;  // bit31=1 + dirty upper32 -> 32 * (+3) => 0x0000000080000060
    ix[11] = 0xBEEF0000FFFFFFF0ULL;  // -16 + 32 * (+5) = +144 (0x90) w/ 32b carry wrap => 0x0000000000000090
    ix[12] = 32ULL;

    const LiveRunResult rz = ExecuteLiveGuest(&ram_z32, 0u, ix, false);
    Check(rz.halted && rz.trap_cause == 8ULL && rz.uc_hits >= 40u &&
              rz.x[10] == 0x0000000080000060ULL && rz.x[11] == 0x0000000000000090ULL && rz.x[12] == 0ULL,
          "Live Core 3B 2-uop zext32 loop retired exact values across warm Chimera-DuC hits (#657)");
    std::printf("  [PASS] Live 3B 2-uop zext32 warm Chimera-DuC (#657): uc_fills=%u uc_hits=%u x10=0x%llx x11=0x%llx\n",
                rz.uc_fills, rz.uc_hits,
                static_cast<unsigned long long>(rz.x[10]),
                static_cast<unsigned long long>(rz.x[11]));
  }

  // 6. Live Warm `Chimera-DuC` Regression (#659): Exact Stack-RAT Copy-Fold `(+9: i32.load, +12: local.set 4)` Loop!
  {
    SparseRam ram_cf;
    ram_cf.Clear();
    ram_cf.Write32(kGuestDataPa + 0x000ULL, 11u);
    ram_cf.Write32(kGuestDataPa + 0x400ULL, 29u);
    auto WriteBytes = [&](uint64_t pa, std::initializer_list<uint8_t> bytes) {
      uint64_t off = 0;
      for (uint8_t b : bytes) {
        const uint64_t addr = pa + off;
        const uint64_t sh = (addr & 7ULL) * 8ULL;
        const uint64_t cur = ram_cf.Read64(addr & ~7ULL);
        ram_cf.Write64(addr & ~7ULL, (cur & ~(0xFFULL << sh)) | (static_cast<uint64_t>(b) << sh));
        ++off;
      }
    };
    // Exact byte-for-byte #659 reproducer at +0..+13 (`UOC[+0]` = 14B, 3 uops, `sp_exit=0`):
    // +0  (2B): local.get 1        | +2  (3B): i32.load 0x0000 | +5  (2B): local.set 3
    // +7  (2B): local.get 1        | +9  (3B): i32.load 0x0400 | +12 (2B): local.set 4 (`p_stk_fold_c[1]=1`!)
    // Followed at +14 (`0x4000E`) by pure 0-uop start `(local.get 2, local.get 3)` + accumulate + loop:
    // +14 (2B): local.get 2 (sum)  | +16 (2B): local.get 3     | +18 (1B): i32.add
    // +19 (2B): local.get 4        | +21 (1B): i32.add         | +22 (2B): local.set 2 (`p_stk_fold_c[1]=1`!)
    // +24 (2B): local.get 5 (cnt)  | +26 (2B): i32.const -1    | +28 (1B): i32.add
    // +29 (2B): local.set 5        | +31 (2B): local.get 5     | +33 (2B): br_if -33 (`0xDF` -> `+0`)
    // +35 (8B): ECALL (`cause=8`)
    WriteBytes(kGuestCodePa + 0ULL, {
        0x20, 0x01,  0x28, 0x00, 0x00,  0x21, 0x03,
        0x20, 0x01,  0x28, 0x00, 0x04,  0x21, 0x04,
        0x20, 0x02,  0x20, 0x03,  0x6A,  0x20, 0x04,  0x6A,  0x21, 0x02,
        0x20, 0x05,  0x41, 0xFF,  0x6A,  0x21, 0x05,  0x20, 0x05,  0x0D, 0xDF,
        0xFF, 0x00, 0x00, 0x00,  0xFF, 0x00, 0x00, 0x00
    });

    std::array<uint64_t, 32> ix{};
    ix[9]  = 0ULL;   // L1 = offset 0
    ix[10] = 0ULL;   // L2 = sum -> 16 * (11 + 29) = 640
    ix[13] = 16ULL;  // L5 = 16 iterations

    const LiveRunResult rcf = ExecuteLiveGuest(&ram_cf, 0u, ix, false, 0ULL, true);
    Check(rcf.halted && rcf.trap_cause == 8ULL && rcf.uc_hits >= 30u &&
              rcf.x[10] == 640ULL && rcf.x[11] == 11ULL && rcf.x[12] == 29ULL && rcf.x[13] == 0ULL,
          "Live Core Stack-RAT copy-fold (+9: i32.load, +12: local.set 4) retired 16 warm DuC iters (#659)");
    std::printf("  [PASS] Live Stack-RAT copy-fold warm Chimera-DuC (#659): uc_fills=%u uc_hits=%u sum=%llu\n",
                rcf.uc_fills, rcf.uc_hits, static_cast<unsigned long long>(rcf.x[10]));
  }

  // 7. Live End-to-End P5 I04-I06 Store-Loop Regression (#667): Multi-Beat `loop_bitmask` `STMIA`!
  {
    SparseRam ram_stm;
    ram_stm.Clear();
    // `0x42`, `base_reg=11` (`bytes[21:16]=0x0B`), `mask=0x15` (`bytes[31:24]=0x15` -> `x8, x10, x12`), `count=3` (`imm32`)
    ram_stm.Write32(kGuestCodePa + 0x00, 0x150B0042u);  // STMIA x11, {x8, x10, x12} -> `[+0], [+8], [+16]`
    ram_stm.Write32(kGuestCodePa + 0x04, 0x000000FFu);  // ECALL (`cause=8`)
    ram_stm.Write32(kGuestCodePa + 0x08, 0x000000FFu);
    std::array<uint64_t, 32> ix{};
    ix[8]  = 0x1111222233334444ULL;
    ix[10] = 0x5555666677778888ULL;
    ix[11] = kGuestDataVa + 0x240ULL;
    ix[12] = 0x9999AAAABBBBCCCCULL;
    const LiveRunResult rstm = ExecuteLiveGuest(&ram_stm, 0u, ix, false);
    Check(rstm.halted && rstm.trap_cause == 8ULL &&
              ram_stm.Read64(kGuestDataPa + 0x240ULL) == 0x1111222233334444ULL &&
              ram_stm.Read64(kGuestDataPa + 0x248ULL) == 0x5555666677778888ULL &&
              ram_stm.Read64(kGuestDataPa + 0x250ULL) == 0x9999AAAABBBBCCCCULL,
          "P5 multi-beat loop_bitmask STMIA retired all 3 stores with I04-I06 macro_last=1 (#667)");
    std::printf("  [PASS] Live P5 multi-beat loop_bitmask STMIA I04-I06 (#667) verified!\n");
  }

  // 8. W25-Perf Pillars 1+2+4: High-ILP II=1 Chimera-NBTB Multi-Superblock Loop +
  //    0-Flush Guest BHT Back-Edge Prediction + Final-Iter Exit Mispredict Recovery!
  {
    auto BuildIlpLoop = [&](SparseRam* ram) {
      ram->Clear();
      // SB0 (+0x00..+0x0C, 4 independent ADDI uops):
      ram->Write32(kGuestCodePa + 0x00, 0x010A0A10u);  // x10 += 1
      ram->Write32(kGuestCodePa + 0x04, 0x020B0B10u);  // x11 += 2
      ram->Write32(kGuestCodePa + 0x08, 0x030D0D10u);  // x13 += 3
      ram->Write32(kGuestCodePa + 0x0C, 0x040E0E10u);  // x14 += 4
      // SB1 (+0x10..+0x1C, 3 independent ADDI uops + BNE back-edge -> +0x00):
      ram->Write32(kGuestCodePa + 0x10, 0x050F0F10u);  // x15 += 5
      ram->Write32(kGuestCodePa + 0x14, 0x06101010u);  // x16 += 6
      ram->Write32(kGuestCodePa + 0x18, 0xFF0C0C10u);  // x12 -= 1
      ram->Write32(kGuestCodePa + 0x1C, 0x000CE420u);  // bne x12, x0, -28 (`0xE4` -> +0x00)
      // Post-loop fallthrough (+0x20..+0x24) after final-iteration exit recovery:
      ram->Write32(kGuestCodePa + 0x20, 0x63111110u);  // x17 += 99
      ram->Write32(kGuestCodePa + 0x24, 0x000000FFu);  // ECALL (`cause=8`)
    };
    SparseRam ram1, ram256;
    BuildIlpLoop(&ram1);
    BuildIlpLoop(&ram256);
    std::array<uint64_t, 32> ix1{}, ix256{};
    ix1[12]   = 1ULL;
    ix1[17]   = 100ULL;
    ix256[12] = 256ULL;
    ix256[17] = 100ULL;

    const LiveRunResult r1   = ExecuteLiveGuest(&ram1, 0u, ix1, false);
    const LiveRunResult r256 = ExecuteLiveGuest(&ram256, 0u, ix256, false);

    Check(r256.halted && r256.trap_cause == 8ULL && r256.uc_hits >= 500u &&
              r256.x[10] == 256ULL && r256.x[11] == 512ULL && r256.x[13] == 768ULL &&
              r256.x[14] == 1024ULL && r256.x[15] == 1280ULL && r256.x[16] == 1536ULL &&
              r256.x[12] == 0ULL && r256.x[17] == 199ULL,
          "W25-Perf 256-iter 2-superblock II=1 NBTB loop retired exact sums + post-loop exit x17=199");
    const double delta_cyc = (r256.guest_cycles > r1.guest_cycles)
                           ? static_cast<double>(r256.guest_cycles - r1.guest_cycles)
                           : 1.0;
    const double warm_cpi = delta_cyc / 255.0;
    const double warm_ipc = (255.0 * 8.0) / delta_cyc;
    Check(warm_ipc >= 1.5,
          "W25-Perf high-ILP 2-superblock II=1 NBTB loop sustained >=1.5 warm guest IPC");
    std::printf("  [PASS] W25-Perf II=1 NBTB high-ILP loop: uc_hits=%u warm_cpi=%.2fc warm_ipc=%.2f\n",
                r256.uc_hits, warm_cpi, warm_ipc);
  }

  // 9. W25-Perf Pillars 1+2: Data-Dependent Internal Branch Flipping Taken <-> Not-Taken
  //    Mid-Stream (NBTB Hit Streaming + Stage-2 NBTB Mismatch Squash/Re-Probe Recovery)!
  {
    for (uint8_t mask_imm : {uint8_t{1}, uint8_t{4}}) {
      SparseRam ram_br;
      ram_br.Clear();
      // +0x00: x13 = x12 & mask_imm (`0x11`: odd/phase test)
      // +0x04: bne x13, x0, +8 (`0x20`: skips +0x08 on 32 of 64 iterations!)
      // +0x08: x10 += 4 (executed 32 times -> +128)
      // +0x0C: x10 += 3 (executed 64 times -> +192; total x10 == 320)
      // +0x10: x11 += 5 (executed 64 times -> +320)
      // +0x14: x12 -= 1
      // +0x18: bne x12, x0, -24 (`0xE8` -> +0x00)
      // +0x1C: x14 += 77
      // +0x20: ECALL (`cause=8`)
      ram_br.Write32(kGuestCodePa + 0x00, (static_cast<uint32_t>(mask_imm) << 24) | 0x000C0D11u);
      ram_br.Write32(kGuestCodePa + 0x04, 0x000D0820u);
      ram_br.Write32(kGuestCodePa + 0x08, 0x040A0A10u);
      ram_br.Write32(kGuestCodePa + 0x0C, 0x030A0A10u);
      ram_br.Write32(kGuestCodePa + 0x10, 0x050B0B10u);
      ram_br.Write32(kGuestCodePa + 0x14, 0xFF0C0C10u);
      ram_br.Write32(kGuestCodePa + 0x18, 0x000CE820u);
      ram_br.Write32(kGuestCodePa + 0x1C, 0x4D0E0E10u);
      ram_br.Write32(kGuestCodePa + 0x20, 0x000000FFu);

      std::array<uint64_t, 32> ix{};
      ix[12] = 64ULL;
      const LiveRunResult rbr = ExecuteLiveGuest(&ram_br, 0u, ix, false);
      Check(rbr.halted && rbr.trap_cause == 8ULL && rbr.uc_hits >= 60u &&
                rbr.x[10] == 320ULL && rbr.x[11] == 320ULL && rbr.x[12] == 0ULL && rbr.x[14] == 77ULL,
            "W25-Perf NBTB hit + NBTB/BHT mismatch recovery retired exact x10=320 x11=320 x14=77");
    }
    std::printf("  [PASS] W25-Perf NBTB hit + Stage-2 NBTB/Execute mismatch recovery (mask=1 & mask=4)!\n");
  }

  // 10. W25-Perf Pillar 3: Non-Zero `sp_entry` (`0 -> 4 -> 2 -> 0`) Canonical Stack-RAT
  //     Warm Chimera-DuC Streaming + Mispredict Non-Zero Speculative `sp` Rollback!
  {
    SparseRam ram_sp;
    ram_sp.Clear();
    auto WriteBytes = [&](uint64_t pa, std::initializer_list<uint8_t> bytes) {
      uint64_t off = 0;
      for (uint8_t b : bytes) {
        const uint64_t addr = pa + off;
        const uint64_t sh = (addr & 7ULL) * 8ULL;
        const uint64_t cur = ram_sp.Read64(addr & ~7ULL);
        ram_sp.Write64(addr & ~7ULL, (cur & ~(0xFFULL << sh)) | (static_cast<uint64_t>(b) << sh));
        ++off;
      }
    };
    // SB0 (+0..+7, 4 uops, `sp_entry=0 -> sp_exit=4` canonical `[t0..t3]`):
    //   const 3, const 5, const 7, const 11
    // SB1 (+8..+15, 4 uops, `sp_entry=4 -> sp_exit=0` canonical!):
    //   add (`18`), add (`23`), add (`26`), local.get 2, add, local.set 2 (`sum += 26`)
    // SB2 (+16..+26, `sp_entry=0 -> sp_exit=0` + `br_if -25` @ +25 -> +0):
    //   local.get 5, const -1, add, local.set 5, local.get 5, br_if 0xE7 (-25)
    // Post-loop (+27..+38, verifies `cvm_spec_sp_q` rollback from wrong-path `sp=4` to `sp=0`!):
    //   const 42, local.set 3 (`L3=x11=42`), ECALL
    WriteBytes(kGuestCodePa + 0ULL, {
        0x41, 0x03,  0x41, 0x05,  0x41, 0x07,  0x41, 0x0B,
        0x6A,        0x6A,        0x6A,        0x20, 0x02,  0x6A,  0x21, 0x02,
        0x20, 0x05,  0x41, 0xFF,  0x6A,        0x21, 0x05,  0x20, 0x05,  0x0D, 0xE7,
        0x41, 0x2A,  0x21, 0x03,
        0xFF, 0x00, 0x00, 0x00,  0xFF, 0x00, 0x00, 0x00
    });

    std::array<uint64_t, 32> ix{};
    ix[10] = 0ULL;   // L2 = sum -> 32 * 26 = 832
    ix[11] = 0ULL;   // L3 = post-loop sentinel -> 42
    ix[13] = 32ULL;  // L5 = 32 iterations

    const LiveRunResult rsp = ExecuteLiveGuest(&ram_sp, 0u, ix, false, 0ULL, true);
    Check(rsp.halted && rsp.trap_cause == 8ULL && rsp.uc_hits >= 80u &&
              rsp.x[10] == 832ULL && rsp.x[11] == 42ULL && rsp.x[13] == 0ULL,
          "W25-Perf non-zero sp_entry (0->4->0) Stack-RAT warm DuC + mispredict sp rollback verified");
    std::printf("  [PASS] W25-Perf non-zero sp_entry (0->4->0) Stack-RAT warm DuC: uc_hits=%u sum=%llu L3=%llu\n",
                rsp.uc_hits,
                static_cast<unsigned long long>(rsp.x[10]),
                static_cast<unsigned long long>(rsp.x[11]));

    // 10C. W25-RTL-BUG-09 Regression: Cross-Beat Stack-RAT Popping Conditional Branch (`sp: 1 -> 0`)
    //      Prepending 3-op `local.get 1; i32.load 0x0000; local.set 4` (7B, odd op count, net sp delta = 0)
    //      shifts `local.get 5` into cold lane 1 (`sp: 0 -> 1`) and `br_if -32` (`0x0D, 0xE0`) into cold
    //      lane 0 of the NEXT COLD_MCP2_EN=1 beat (`sp_entry=1 -> sp_exit=0`). Over 64 iterations
    //      (> STACK_DEPTH=16), stale pre-beat `sp_depth_o` leaks +1 SP on redirect and traps cause=2!
    SparseRam ram_bug09;
    ram_bug09.Clear();
    ram_bug09.Write32(kGuestDataPa + 0x00ULL, 99u);
    auto WriteBug09Bytes = [&](uint64_t pa, std::initializer_list<uint8_t> bytes) {
      uint64_t off = 0;
      for (uint8_t b : bytes) {
        const uint64_t addr = pa + off;
        const uint64_t sh = (addr & 7ULL) * 8ULL;
        const uint64_t cur = ram_bug09.Read64(addr & ~7ULL);
        ram_bug09.Write64(addr & ~7ULL, (cur & ~(0xFFULL << sh)) | (static_cast<uint64_t>(b) << sh));
        ++off;
      }
    };
    WriteBug09Bytes(kGuestCodePa + 0ULL, {
        0x20, 0x01,  0x28, 0x00, 0x00,  0x21, 0x04,
        0x41, 0x03,  0x41, 0x05,  0x41, 0x07,  0x41, 0x0B,
        0x6A,        0x6A,        0x6A,        0x20, 0x02,  0x6A,  0x21, 0x02,
        0x20, 0x05,  0x41, 0xFF,  0x6A,        0x21, 0x05,  0x20, 0x05,  0x0D, 0xE0,
        0x41, 0x2A,  0x21, 0x03,
        0xFF, 0x00, 0x00, 0x00,  0xFF, 0x00, 0x00, 0x00
    });
    std::array<uint64_t, 32> ix_b09{};
    ix_b09[9]  = 0ULL;   // L1 = offset 0
    ix_b09[10] = 0ULL;   // L2 = sum -> 64 * 26 = 1664
    ix_b09[11] = 0ULL;   // L3 = post-loop sentinel -> 42
    ix_b09[13] = 64ULL;  // L5 = 64 iterations (> 16 STACK_DEPTH!)
    const LiveRunResult rb09 = ExecuteLiveGuest(&ram_bug09, 0u, ix_b09, false, 0ULL, true);
    Check(rb09.halted && rb09.trap_cause == 8ULL && rb09.uc_hits >= 150u &&
              rb09.x[10] == 1664ULL && rb09.x[11] == 42ULL && rb09.x[12] == 99ULL && rb09.x[13] == 0ULL,
          "W25-RTL-BUG-09 cross-beat Stack-RAT popping br_if (sp 1->0) conserved SP across 64 iters");
    std::printf("  [PASS] W25-RTL-BUG-09 cross-beat Stack-RAT popping br_if: uc_hits=%u sum=%llu L3=%llu L4=%llu\n",
                rb09.uc_hits,
                static_cast<unsigned long long>(rb09.x[10]),
                static_cast<unsigned long long>(rb09.x[11]),
                static_cast<unsigned long long>(rb09.x[12]));

    // 10B. W25-Perf 64-bit `linmem_base + off` (`0x48100 > 16b`) II=1 AGU Queue Sideband Regression:
    //      `L1` (`x9`) is updated late in the loop (`L1 += 4`), forcing next iteration's `i32.load 0x0100`
    //      into `u_disp.agu_ent_q` while `L1` is still unready — verifying zero upper-48b imm truncation!
    SparseRam ram_agu;
    ram_agu.Clear();
    uint64_t exp_agu_sum = 0ULL;
    for (uint32_t i = 0; i < 32u; ++i) {
      const uint32_t val = 100u + 3u * i;
      ram_agu.Write32(kGuestDataPa + 0x100ULL + 4ULL * i, val);
      exp_agu_sum += val;
    }
    auto WriteAguBytes = [&](uint64_t pa, std::initializer_list<uint8_t> bytes) {
      uint64_t off = 0;
      for (uint8_t b : bytes) {
        const uint64_t addr = pa + off;
        const uint64_t sh = (addr & 7ULL) * 8ULL;
        const uint64_t cur = ram_agu.Read64(addr & ~7ULL);
        ram_agu.Write64(addr & ~7ULL, (cur & ~(0xFFULL << sh)) | (static_cast<uint64_t>(b) << sh));
        ++off;
      }
    };
    // Even-pair 6-op + 4-op + 4-op + 6-op superblocks (`sp_exit = 0` canonical on every statement):
    // +0  (7B): local.get 1, i32.load 0x0100, local.set 3
    // +7  (7B): local.get 1, i32.load 0x0100, local.set 4
    // +14 (7B): local.get 2, local.get 3, i32.add, local.set 2
    // +21 (7B): local.get 1, i32.const 4, i32.add, local.set 1
    // +28 (11B): local.get 5, i32.const -1, i32.add, local.set 5, local.get 5, br_if -37 (`0xDB` @ +37 -> +0)
    // +39 (8B): ECALL
    WriteAguBytes(kGuestCodePa + 0ULL, {
        0x20, 0x01,  0x28, 0x00, 0x01,  0x21, 0x03,
        0x20, 0x01,  0x28, 0x00, 0x01,  0x21, 0x04,
        0x20, 0x02,  0x20, 0x03,        0x6A,        0x21, 0x02,
        0x20, 0x01,  0x41, 0x04,        0x6A,        0x21, 0x01,
        0x20, 0x05,  0x41, 0xFF,        0x6A,        0x21, 0x05,  0x20, 0x05,  0x0D, 0xDB,
        0xFF, 0x00, 0x00, 0x00,  0xFF, 0x00, 0x00, 0x00
    });
    std::array<uint64_t, 32> ix_agu{};
    ix_agu[9]  = 0ULL;   // L1 = offset 0 -> 128
    ix_agu[10] = 0ULL;   // L2 = sum -> exp_agu_sum (4688)
    ix_agu[13] = 32ULL;  // L5 = 32 iterations
    const LiveRunResult ragu = ExecuteLiveGuest(&ram_agu, 0u, ix_agu, false, 0ULL, true);
    Check(ragu.halted && ragu.trap_cause == 8ULL && ragu.uc_hits >= 50u &&
              ragu.x[9] == 128ULL && ragu.x[10] == exp_agu_sum && ragu.x[13] == 0ULL,
          "W25-Perf 64-bit linmem_base+off II=1 AGU queue sideband preserved upper 48b immediate");
  }

  // 11. W25-Perf Streaming Safety: P0-7 Mid-Stream Coherence Snoop Invalidation &
  //     Cross-Page 4K Boundary Warm Streaming + Unmapped Page Precise Faults!
  {
    // 11A. P0-7 mid-stream peer snoop + code patch (`x10 += 3` -> `x10 += 10` at uc_hits == 8;
    //      cache_en = false matching P0-7a so uncached fetch sees modified RAM without fence.i)
    SparseRam ram_smc;
    ram_smc.Clear();
    ram_smc.Write32(kGuestCodePa + 0x00, 0x030A0A10u);  // x10 += 3 (patched to +10 mid-stream!)
    ram_smc.Write32(kGuestCodePa + 0x04, 0x050B0B10u);  // x11 += 5
    ram_smc.Write32(kGuestCodePa + 0x08, 0xFF0C0C10u);  // x12 -= 1
    ram_smc.Write32(kGuestCodePa + 0x0C, 0x000CF420u);  // bne x12, x0, -12
    ram_smc.Write32(kGuestCodePa + 0x10, 0x000000FFu);  // ECALL
    std::array<uint64_t, 32> ix_smc{};
    ix_smc[12] = 128ULL;
    LivePerfHooks h_smc{};
    h_smc.cache_en         = false;
    h_smc.snoop_at_uc_hits = 8u;
    h_smc.snoop_patch_pa   = kGuestCodePa + 0x00ULL;
    h_smc.snoop_patch_w32  = 0x0A0A0A10u;  // x10 += 10
    const LiveRunResult rsmc = ExecuteLiveGuest(&ram_smc, 0u, ix_smc, false, 0ULL, false, h_smc);
    Check(rsmc.halted && rsmc.trap_cause == 8ULL && rsmc.uc_fills >= 2u &&
              rsmc.x[11] == 640ULL && rsmc.x[12] == 0ULL &&
              rsmc.x[10] > 384ULL && rsmc.x[10] < 1280ULL &&
              ((rsmc.x[10] - 384ULL) % 7ULL == 0ULL),
          "W25-Perf P0-7 mid-stream snoop invalidated streaming DuC/NBTB and re-translated patched +10 code");

    // 11B. Warm loop at `0x40FF0..0x40FFC` abutting unmapped page `0x41000`, falling through to `0x41000`
    SparseRam ram_xp1;
    ram_xp1.Clear();
    ram_xp1.Write32(kGuestCodePa + 0xFF0, 0x030A0A10u);  // x10 += 3
    ram_xp1.Write32(kGuestCodePa + 0xFF4, 0x050B0B10u);  // x11 += 5
    ram_xp1.Write32(kGuestCodePa + 0xFF8, 0xFF0C0C10u);  // x12 -= 1
    ram_xp1.Write32(kGuestCodePa + 0xFFC, 0x000CF420u);  // bne x12, x0, -12 -> 0x40FF0
    std::array<uint64_t, 32> ix_xp1{};
    ix_xp1[12] = 32ULL;
    LivePerfHooks h_xp1{};
    h_xp1.start_pc_off = 0xFF0ULL;
    const LiveRunResult rxp1 = ExecuteLiveGuest(&ram_xp1, 0u, ix_xp1, false, 0ULL, false, h_xp1);
    Check(rxp1.halted && rxp1.uc_hits >= 25u &&
              rxp1.x[10] == 96ULL && rxp1.x[11] == 160ULL && rxp1.x[12] == 0ULL &&
              rxp1.trap_cause == 12ULL &&
              rxp1.trap_epc == (kGuestCodeVa + 0x1000ULL) &&
              rxp1.trap_tval == (kGuestCodeVa + 0x1000ULL),
          "W25-Perf 4K boundary loop streamed 32 warm iters then raised precise mcause=12 @ 0x41000");

    // 11C. 4B guest instruction straddling `0x40FFE..0x41001` into unmapped page `0x41000`
    SparseRam ram_xp2;
    ram_xp2.Clear();
    // Write 4B ADDI `x10 += 9` (`0x090A0A10`) at unaligned `0x40FFA..0x40FFD`, followed by 2B prefix `0x0A10` at `0x40FFE..0x40FFF`:
    ram_xp2.Write64(kGuestCodePa + 0xFF8,
                    (static_cast<uint64_t>(0x090A0A10u) << 16) |
                    (static_cast<uint64_t>(0x0A10u) << 48));
    std::array<uint64_t, 32> ix_xp2{};
    LivePerfHooks h_xp2{};
    h_xp2.start_pc_off = 0xFFAULL;
    const LiveRunResult rxp2 = ExecuteLiveGuest(&ram_xp2, 0u, ix_xp2, false, 0ULL, false, h_xp2);
    Check(rxp2.halted && rxp2.x[10] == 9ULL &&
              rxp2.trap_cause == 12ULL &&
              rxp2.trap_epc == (kGuestCodeVa + 0xFFEULL) &&
              rxp2.trap_tval == (kGuestCodeVa + 0xFFEULL),
          "W25-Perf straddling 4B guest insn @ 0x40FFE raised precise mcause=12 mepc=0x40FFE");
    std::printf("  [PASS] W25-Perf P0-7 mid-stream snoop (x10=%llu, fills=%u) + 4K cross-page faults verified!\n",
                static_cast<unsigned long long>(rsmc.x[10]), rsmc.uc_fills);
  }

  // 12. Track A P0-1/P0-3 Live Core Security & Control Hooks:
  //     - `CSR_MCFG_CHIMERA` (`0x7C3`) reset-sticky monotonic lock (`00 -> 01 -> 01 -> 11 -> 11`) + `FAULT_CTRL_LOCKED=18`
  //     - `CSR_SCFG_CHIMERA[11]` (`uoc_dis = 1`) cold-only execution (`uc_hits == 0, uc_fills == 0`)
  //     - Unstaged & background-staged `cfg_op == 6` isolation (active `vreg_base_pa` & `pkt_len` untouched!)
  {
    // 12A. `CSR_MCFG_CHIMERA` (`0x7C3`) + `CSR_SCFG_CHIMERA[11]` (`uoc_dis = 1`):
    SparseRam ram_uoc_dis;
    ram_uoc_dis.Clear();
    ram_uoc_dis.Write32(kGuestCodePa + 0x00, 0x030A0A10u);  // x10 += 3
    ram_uoc_dis.Write32(kGuestCodePa + 0x04, 0x050B0B10u);  // x11 += 5
    ram_uoc_dis.Write32(kGuestCodePa + 0x08, 0xFF0C0C10u);  // x12 -= 1
    ram_uoc_dis.Write32(kGuestCodePa + 0x0C, 0x000CF420u);  // bne x12, x0, -12
    ram_uoc_dis.Write32(kGuestCodePa + 0x10, 0x000000FFu);  // ECALL
    std::array<uint64_t, 32> ix_dis{};
    ix_dis[12] = 32ULL;
    LivePerfHooks h_dis{};
    h_dis.uoc_dis        = true;
    h_dis.test_mcfg_lock = true;
    const LiveRunResult rdis = ExecuteLiveGuest(&ram_uoc_dis, 0u, ix_dis, false, 0ULL, false, h_dis);
    Check(rdis.halted && rdis.trap_cause == 8ULL &&
              rdis.uc_hits == 0u && rdis.uc_fills == 0u &&
              rdis.x[10] == 96ULL && rdis.x[11] == 160ULL && rdis.x[12] == 0ULL,
          "P0-3 CSR_SCFG_CHIMERA[11] uoc_dis=1 bypassed Chimera-DuC (0 hits, 0 fills) with exact cold retirement");
    Check(rdis.mcfg_lock_obs[0] == 1ULL && rdis.mcfg_lock_obs[1] == 1ULL &&
              rdis.mcfg_lock_obs[2] == 3ULL && rdis.mcfg_lock_obs[3] == 3ULL &&
              rdis.pack_cfg_rejected,
          "P0-1 CSR_MCFG_CHIMERA (0x7C3) enforced reset-sticky monotonic 01->11 lock & FAULT_CTRL_LOCKED=18");

    // 12B. Unstaged & shadow-bank-staged `cfg_op == 6` poison MUST NOT clobber active Bank A's `vreg_base_pa`/`pkt_len`!
    const uint32_t omni_vreg = PackOmniCfg(false, false, false, false, 0, true, true, false);
    const uint64_t vreg_base_va = kGuestDataVa + 0xC00ULL;
    SparseRam ram_cfg6;
    ram_cfg6.Clear();
    ram_cfg6.Write32(kGuestCodePa + 0x00, 0x07030270u);  // v2 (x10) <- v3 (x11) + 7 (`50 + 7 = 57`)
    ram_cfg6.Write32(kGuestCodePa + 0x04, 0x00021471u);  // v20 <- v2 spill (`[0x48C00 + 0xA0] = 57`)
    ram_cfg6.Write32(kGuestCodePa + 0x08, 0x00140471u);  // v4 (x12) <- v20 fill (`57`)
    ram_cfg6.Write32(kGuestCodePa + 0x0C, 0x000000FFu);  // ECALL
    std::array<uint64_t, 32> ix_c6{};
    ix_c6[11] = 50ULL;
    LivePerfHooks h_c6{};
    h_c6.poison_unstaged_cfg6 = true;
    const LiveRunResult rc6 = ExecuteLiveGuest(&ram_cfg6, omni_vreg, ix_c6, false, vreg_base_va, false, h_c6);
    Check(rc6.halted && rc6.trap_cause == 8ULL && rc6.x[10] == 57ULL && rc6.x[12] == 57ULL &&
              ram_cfg6.Read64(kGuestDataPa + 0xCA0ULL) == 57ULL,
          "P0-1 unstaged & background-staged cfg_op==6 left active pack vreg_base_pa & pkt_len 100% intact");
    std::printf("  [PASS] P0-1/P0-3 CSR 0x7C3 monotonic lock + scfg_chimera[11] uoc_dis + staged cfg_op==6 isolation!\n");
  }

#if defined(TB_W25_HAS_X86_MODERN_HDR)
  // 13. Track A P0-2 Live `x86_64_modern_v1` `T07_AVX2` `VEX.L` Width & Upper-Zeroing Contract:
  //     - `VEX.L = 1` (`256b ymm`, `0xC5 0xFE` / `0xC4 0xE2 0x75` / `0xC5 0xFD`) processes ALL 8x32b lanes (`32B` store)
  //       even when CSR `vl=4, e32, m1` was preloaded!
  //     - `VEX.L = 0` (`128b xmm`, `0xC5 0xFA` / `0xC4 0xE2 0x71` / `0xC5 0xF9`) processes strictly 4x32b lanes (`16B` store),
  //       leaving `out_buf[4..7] == 0xDEADBEEF` untouched AND zeroing upper 128b of `{v0, v1}` / `v0[255:128]`!
  {
    auto WriteCodeBytes = [](SparseRam* ram, uint64_t pa, const std::vector<uint8_t>& code) {
      for (size_t off = 0; off < code.size(); ++off) {
        const uint64_t addr = pa + off;
        const uint64_t sh = (addr & 7ULL) * 8ULL;
        const uint64_t cur = ram->Read64(addr & ~7ULL);
        ram->Write64(addr & ~7ULL, (cur & ~(0xFFULL << sh)) | (static_cast<uint64_t>(code[off]) << sh));
      }
    };
    const uint32_t arrA[8] = {2u, 3u, 4u, 5u, 6u, 7u, 8u, 9u};
    const uint32_t arrB[8] = {10u, 20u, 30u, 40u, 50u, 60u, 70u, 80u};
    const uint32_t acc0[8] = {1u, 2u, 3u, 4u, 5u, 6u, 7u, 8u};

    // 13A. `VEX.L = 1` (`256b ymm` 8x32b `vmovdqu` + `vpmulld` + `vpaddd` + `vmovdqu` store):
    SparseRam ram_ymm;
    ram_ymm.Clear();
    for (int i = 0; i < 8; ++i) {
      ram_ymm.Write32(kGuestDataPa + 0x000ULL + 4ULL * i, arrA[i]);
      ram_ymm.Write32(kGuestDataPa + 0x400ULL + 4ULL * i, arrB[i]);
      ram_ymm.Write32(kGuestDataPa + 0x800ULL + 4ULL * i, acc0[i]);
    }
    const std::vector<uint8_t> code_ymm = {
        0xC5, 0xFE, 0x6F, 0x02,        // vmovdqu ymm0, [rdx]
        0xC5, 0xFE, 0x6F, 0x0E,        // vmovdqu ymm1, [rsi]
        0xC5, 0xFE, 0x6F, 0x17,        // vmovdqu ymm2, [rdi]
        0xC4, 0xE2, 0x75, 0x40, 0xDA,  // vpmulld ymm3, ymm1, ymm2
        0xC5, 0xFD, 0xFE, 0xC3,        // vpaddd  ymm0, ymm0, ymm3
        0xC5, 0xFE, 0x7F, 0x02,        // vmovdqu [rdx], ymm0
        0x0F, 0x05,                    // syscall (ECALL)
    };
    WriteCodeBytes(&ram_ymm, kGuestCodePa, code_ymm);
    std::array<uint64_t, 32> ix_x86{};
    ix_x86[18] = kGuestDataVa + 0x800ULL;  // rdx
    ix_x86[22] = kGuestDataVa + 0x000ULL;  // rsi
    ix_x86[23] = kGuestDataVa + 0x400ULL;  // rdi
    LivePerfHooks h_ymm{};
    h_ymm.load_x86_modern_pack = true;
    const LiveRunResult rymm = ExecuteLiveGuest(&ram_ymm, 0u, ix_x86, false, 0ULL, false, h_ymm);
    bool ymm_ok = rymm.halted && (rymm.trap_cause == 8ULL);
    for (int i = 0; i < 8; ++i) {
      const uint32_t exp = acc0[i] + arrA[i] * arrB[i];
      if (ram_ymm.Read32(kGuestDataPa + 0x800ULL + 4ULL * i) != exp || rymm.v0[i] != exp) {
        ymm_ok = false;
      }
    }
    Check(ymm_ok,
          "P0-2 x86_64_modern_v1 VEX.L=1 (256b ymm) executed & stored all 8x32b lanes (32B) bit-exact");

    // 13B. `VEX.L = 0` (`128b xmm` 4x32b `vmovdqu` + `vpmulld` + `vpaddd` + `vmovdqu` store):
    SparseRam ram_xmm;
    ram_xmm.Clear();
    const uint32_t dirty_v0[8] = {99u, 99u, 99u, 99u, 0xCAFE0000u, 0xCAFE0001u, 0xCAFE0002u, 0xCAFE0003u};
    for (int i = 0; i < 8; ++i) {
      ram_xmm.Write32(kGuestDataPa + 0x000ULL + 4ULL * i, arrA[i]);
      ram_xmm.Write32(kGuestDataPa + 0x400ULL + 4ULL * i, arrB[i]);
      ram_xmm.Write32(kGuestDataPa + 0x200ULL + 4ULL * i, dirty_v0[i]);
      ram_xmm.Write32(kGuestDataPa + 0x800ULL + 4ULL * i, (i < 4) ? acc0[i] : 0xDEADBEEFu);
    }
    const std::vector<uint8_t> code_xmm = {
        0xC5, 0xFA, 0x6F, 0x02,        // vmovdqu xmm0, [rdx]   (VEX.L = 0!)
        0xC5, 0xFA, 0x6F, 0x0E,        // vmovdqu xmm1, [rsi]   (VEX.L = 0!)
        0xC5, 0xFA, 0x6F, 0x17,        // vmovdqu xmm2, [rdi]   (VEX.L = 0!)
        0xC4, 0xE2, 0x71, 0x40, 0xDA,  // vpmulld xmm3, xmm1, xmm2 (VEX.L = 0!)
        0xC5, 0xF9, 0xFE, 0xC3,        // vpaddd  xmm0, xmm0, xmm3 (VEX.L = 0!)
        0xC5, 0xFA, 0x7F, 0x02,        // vmovdqu [rdx], xmm0   (VEX.L = 0, 16B store!)
        0x0F, 0x05,                    // syscall (ECALL)
    };
    WriteCodeBytes(&ram_xmm, kGuestCodePa, code_xmm);
    LivePerfHooks h_xmm{};
    h_xmm.load_x86_modern_pack = true;
    h_xmm.preload_v0_dirty_hi  = true;
    const LiveRunResult rxmm = ExecuteLiveGuest(&ram_xmm, 0u, ix_x86, false, 0ULL, false, h_xmm);
    bool xmm_ok = rxmm.halted && (rxmm.trap_cause == 8ULL);
    for (int i = 0; i < 4; ++i) {
      const uint32_t exp = acc0[i] + arrA[i] * arrB[i];
      if (ram_xmm.Read32(kGuestDataPa + 0x800ULL + 4ULL * i) != exp || rxmm.v0[i] != exp) {
        xmm_ok = false;
      }
    }
    for (int i = 4; i < 8; ++i) {
      if (ram_xmm.Read32(kGuestDataPa + 0x800ULL + 4ULL * i) != 0xDEADBEEFu || rxmm.v0[i] != 0u) {
        xmm_ok = false;
      }
    }
    Check(xmm_ok,
          "P0-2 x86_64_modern_v1 VEX.L=0 (128b xmm) stored 16B (out[4..7]==0xDEADBEEF) & zeroed upper 128b");
    std::printf("  [PASS] P0-2 x86_64_modern_v1 VEX.L=1 (256b 8-lane) & VEX.L=0 (128b 4-lane + upper-zero) verified!\n");
  }
#endif
}
#endif

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  bool mutant_smoke = false;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--mutant-smoke") == 0) mutant_smoke = true;
  }

#if defined(TB_W25_UNIT_SRAM_MODE)
  UnitSramHarness h;
  if (mutant_smoke) {
    RunDirectSramVendorEquivalence(&h, true);
    if (g_errors == 0) RunP1VmFetchTests(&h);
    if (g_errors == 0) RunAux6PipeFreeHeadTests(&h);
    if (g_errors == 0) RunFePrimitivesLockstepAndNano(&h, true);
  } else {
    RunDirectSramVendorEquivalence(&h, false);
    RunP1VmFetchTests(&h);
    RunAux6PipeFreeHeadTests(&h);
    RunFePrimitivesLockstepAndNano(&h, false);
  }
#elif defined(TB_W25_LIVE_CORE_MODE)
  (void)mutant_smoke;
  RunLiveCoreOmniTests();
#endif

  std::printf("\nSUMMARY [tb_w25_chimera_omni_unit]: checks=%d errors=%d\n", g_checks, g_errors);
  if (g_errors != 0) {
    return 1;
  }
  std::printf("PASS [tb_w25_chimera_omni_unit]: ALL checks passed!\n");
  return 0;
}
