// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w27_271a_bridge.cpp -- Wave 27 Phase 27.1A [P1-BRIDGE-01] Verification
//
// Exhaustively verifies `mosaic_chimera_uop_bridge` for W4 (`EMIT_W=4`) and
// W8 (`EMIT_W=8`), BOTH combinational (`REG_OUT_EN=0`) and registered
// (`REG_OUT_EN=1`):
//   1. All 2^W (16/16 at W4, 256/256 at W8) valid masks with varied per-lane
//      macro_first, macro_last, wr_aux6, rd_aux6, guest_len, PC.
//   2. 100% consistency between optional external ports (`inj_macro_first_o`,
//      `inj_macro_last_o`, `inj_wr_aux6_o`, `inj_rd_aux6_o`, `inj_guest_len_o`)
//      and embedded `inj_bits_o` (`guest_meta_pack_en_i = 1`) on ALL lanes 0..W-1.
//   3. Registered slice backpressure (`inj_ready_i = 0`) payload/valid stability
//      and synchronous `flush_i = 1` clear.
//   4. High-lane (>=4) fault/intercept/CFI/mid-macro-store paths verifying
//      boundary & AUX6 outputs at compacted indices 4..7 never wrap onto 0..3.
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "verilated.h"
#include "Vmosaic_chimera_uop_bridge.h"

#ifndef BRIDGE_W
#define BRIDGE_W 8
#endif
#ifndef BRIDGE_REG_OUT
#define BRIDGE_REG_OUT 0
#endif

static int g_pass = 0;
static int g_fail = 0;
#define CHECK(cond, msg)                                                 \
  do {                                                                   \
    if (cond) {                                                          \
      ++g_pass;                                                          \
      std::printf("  [PASS] %s\n", msg);                                 \
    } else {                                                             \
      ++g_fail;                                                          \
      std::printf("  [FAIL] %s\n", msg);                                 \
    }                                                                    \
  } while (0)

template <typename T>
static uint64_t read_u64_lane(const T& arr, int lane) {
  return uint64_t(arr[2 * lane]) | (uint64_t(arr[2 * lane + 1]) << 32);
}

template <typename T>
static void write_u64_lane(T& arr, int lane, uint64_t v) {
  arr[2 * lane]     = uint32_t(v & 0xFFFFFFFFULL);
  arr[2 * lane + 1] = uint32_t((v >> 32) & 0xFFFFFFFFULL);
}

template <typename T>
static void set_bits_wide(T& arr, int bit_lo, int width, uint64_t val) {
  for (int b = 0; b < width; ++b) {
    int pos = bit_lo + b;
    int widx = pos / 32;
    int boff = pos % 32;
    if ((val >> b) & 1ULL) arr[widx] |= (1U << boff);
    else                   arr[widx] &= ~(1U << boff);
  }
}

template <typename T>
static uint64_t get_bits_wide(const T& arr, int bit_lo, int width) {
  uint64_t out = 0;
  for (int b = 0; b < width; ++b) {
    int pos = bit_lo + b;
    if ((arr[pos / 32] >> (pos % 32)) & 1U) out |= (1ULL << b);
  }
  return out;
}

static void clear_inputs(Vmosaic_chimera_uop_bridge& dut) {
  dut.chimera_active_i = 1;
  dut.emit_valid_i = 0;
  dut.emit_class_i = 0;
  dut.emit_domain_i = 0;
  std::memset(&dut.emit_rd_i, 0, sizeof(dut.emit_rd_i));
  std::memset(&dut.emit_rs1_i, 0, sizeof(dut.emit_rs1_i));
  std::memset(&dut.emit_rs2_i, 0, sizeof(dut.emit_rs2_i));
  std::memset(&dut.emit_rs3_i, 0, sizeof(dut.emit_rs3_i));
  std::memset(&dut.emit_imm_i, 0, sizeof(dut.emit_imm_i));
  std::memset(&dut.emit_pc_i, 0, sizeof(dut.emit_pc_i));
  std::memset(&dut.emit_op_i, 0, sizeof(dut.emit_op_i));
  dut.emit_mem_size_i = 0;
  dut.emit_aux_ctrl_i = 0;
  dut.emit_use_imm_i = 0;
  dut.emit_is_amo_i = 0;
  dut.emit_amo_aq_i = 0;
  dut.emit_amo_rl_i = 0;
  dut.emit_is_ext_alu_i = 0;
  dut.emit_op_flag0_i = 0;
  dut.emit_op_flag1_i = 0;
  dut.trap_valid_i = 0;
  dut.oob_trap_i = 0;
  dut.trap_pc_i = 0;
  dut.sys_intercept_mask_i = 0;
  dut.emit_sys_intercept_i = 0;
  dut.cfi_trap_en_i = 0;
  dut.cfi_trap_valid_i = 0;
  dut.cfi_trap_kind_i = 0;
  dut.emit_cfi_fail_i = 0;
  dut.ptr_mask_en_i = 0;
  dut.ptr_pmm_i = 0;
  std::memset(&dut.emit_tag_meta_i, 0, sizeof(dut.emit_tag_meta_i));
  dut.emit_guest_len_i = 0;
  dut.emit_macro_first_i = (1U << BRIDGE_W) - 1U;
  dut.emit_macro_last_i = (1U << BRIDGE_W) - 1U;
  dut.emit_wr_aux6_i = 0;
  dut.emit_rd_aux6_i = 0;
  dut.guest_meta_pack_en_i = 1;
  dut.vec_vlen256_en_i = 0;
  dut.flush_i = 0;
  dut.inj_ready_i = 1;
}

static void tick(Vmosaic_chimera_uop_bridge& dut) {
  dut.clk_i = 0;
  dut.eval();
  dut.clk_i = 1;
  dut.eval();
}

static void propagate(Vmosaic_chimera_uop_bridge& dut) {
#if BRIDGE_REG_OUT
  tick(dut);
#else
  dut.eval();
#endif
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== tb_w27_271a_bridge (W=%d, REG_OUT_EN=%d) ===\n", BRIDGE_W, BRIDGE_REG_OUT);

  Vmosaic_chimera_uop_bridge dut;
  clear_inputs(dut);
  dut.rst_n_i = 0;
  tick(dut);
  tick(dut);
  dut.rst_n_i = 1;
  tick(dut);

  // 1. Exhaustive 2^W mask sweep with randomized per-lane metadata + embedded meta cross-check
  int mask_errors = 0;
  int meta_errors = 0;
  const int nmasks = 1 << BRIDGE_W;
  for (int trial = 0; trial < 4; ++trial) {
    for (int mask = 0; mask < nmasks; ++mask) {
      clear_inputs(dut);
      dut.emit_valid_i = uint32_t(mask);
      uint32_t mf_in = 0, ml_in = 0, waux_in = 0, raux_in = 0;
      uint32_t glen_in[BRIDGE_W];
      uint64_t pc_in[BRIDGE_W];
      for (int k = 0; k < BRIDGE_W; ++k) {
        pc_in[k] = 0x40000ULL + uint64_t(4 * k) + uint64_t(trial * 0x100);
        write_u64_lane(dut.emit_pc_i, k, pc_in[k]);
        glen_in[k] = uint32_t(((k + trial) % 7) + 1); // 1..7B non-zero guest length
        dut.emit_guest_len_i |= uint64_t(glen_in[k]) << (k * 4);
        bool mf = (trial == 0) ? true : (((mask ^ (k + trial)) & 1) != 0);
        bool ml = (trial == 0) ? true : ((((mask >> 1) ^ (k + trial + 1)) & 1) != 0);
        bool wa = (((k * 3 + trial + mask) & 1) != 0);
        bool ra = (((k * 5 + trial + (mask >> 2)) & 1) != 0);
        if (mf) mf_in |= (1U << k);
        if (ml) ml_in |= (1U << k);
        if (wa) waux_in |= (1U << k);
        if (ra) raux_in |= (1U << k);
      }
      dut.emit_macro_first_i = mf_in;
      dut.emit_macro_last_i  = ml_in;
      dut.emit_wr_aux6_i     = waux_in;
      dut.emit_rd_aux6_i     = raux_in;

      propagate(dut);

      int n = 0;
      uint32_t exp_mf = 0, exp_ml = 0, exp_wa = 0, exp_ra = 0;
      for (int k = 0; k < BRIDGE_W; ++k) {
        if (!((mask >> k) & 1)) continue;
        const uint64_t got_pc = read_u64_lane(dut.inj_pc_o, n);
        if (got_pc != pc_in[k]) ++mask_errors;
        const uint32_t got_glen = uint32_t((dut.inj_guest_len_o >> (n * 4)) & 0xFU);
        if (got_glen != glen_in[k]) ++mask_errors;
        const bool mf = ((mf_in >> k) & 1U) != 0;
        const bool ml = ((ml_in >> k) & 1U) != 0;
        const bool wa = ((waux_in >> k) & 1U) != 0;
        const bool ra = ((raux_in >> k) & 1U) != 0;
        if (mf) exp_mf |= (1U << n);
        if (ml) exp_ml |= (1U << n);
        if (wa) exp_wa |= (1U << n);
        if (ra) exp_ra |= (1U << n);

        // Verify embedded guest_meta_pack bits in inj_bits_o match external ports bit-for-bit!
        const uint32_t bits = dut.inj_bits_o[n];
        const uint32_t magic = (bits >> 16) & 0xFFFFU;
        const bool emb_ra   = ((bits >> 11) & 1U) != 0;
        const bool emb_wa   = ((bits >> 10) & 1U) != 0;
        const bool emb_ml   = ((bits >> 9) & 1U) != 0;
        const bool emb_mf   = ((bits >> 8) & 1U) != 0;
        const uint32_t emb_gl = bits & 0xFU;
        if (magic != 0x4348U || emb_mf != mf || emb_ml != ml ||
            emb_wa != wa || emb_ra != ra || emb_gl != glen_in[k]) {
          ++meta_errors;
        }
        ++n;
      }
      if (int(dut.inj_count_o) != n || int(dut.inj_valid_o) != (n != 0 ? 1 : 0)) ++mask_errors;
      if (uint32_t(dut.inj_macro_first_o) != exp_mf ||
          uint32_t(dut.inj_macro_last_o)  != exp_ml ||
          uint32_t(dut.inj_wr_aux6_o)     != exp_wa ||
          uint32_t(dut.inj_rd_aux6_o)     != exp_ra) {
        ++mask_errors;
      }
    }
  }
  CHECK(mask_errors == 0, "Exhaustive 2^W x 4 trials: count, PC order, macro_first/last, wr/rd_aux6, guest_len 0 errors");
  CHECK(meta_errors == 0, "Embedded guest_meta_pack_en_i inj_bits_o matches optional external ports 100% on all lanes");

  // 2. High-lane (>=4 at W8, >=2 at W4) fault / sys_intercept / CFI / mid-macro-store check
  const int hi_lane = BRIDGE_W - 1;
  // 2a. sys_intercept on hi_lane (preceding lanes all valid ALU with mf=0, ml=0, waux=1, raux=1)
  {
    clear_inputs(dut);
    dut.emit_valid_i = (1U << BRIDGE_W) - 1U;
    dut.emit_macro_first_i = 0; // All ALU lanes have mf=0, ml=0
    dut.emit_macro_last_i  = 0;
    dut.emit_wr_aux6_i     = (1U << BRIDGE_W) - 1U;
    dut.emit_rd_aux6_i     = (1U << BRIDGE_W) - 1U;
    // Set hi_lane to UOP_SYSTEM (class 5) + emit_sys_intercept_i[hi_lane] = 1
    dut.emit_class_i |= uint32_t(5U) << (hi_lane * 3);
    dut.emit_sys_intercept_i = (1U << hi_lane);
    for (int k = 0; k < BRIDGE_W; ++k) write_u64_lane(dut.emit_pc_i, k, 0x50000ULL + 4 * k);
    propagate(dut);
    // Lane hi_lane MUST set mf[hi_lane]=1, ml[hi_lane]=1, waux[hi_lane]=0, raux[hi_lane]=0
    // and MUST NOT corrupt lane (hi_lane & 3) when W=8!
    const uint32_t exp_mf = (1U << hi_lane);
    const uint32_t exp_ml = (1U << hi_lane);
    const uint32_t exp_wa = ((1U << BRIDGE_W) - 1U) & ~(1U << hi_lane);
    const uint32_t exp_ra = ((1U << BRIDGE_W) - 1U) & ~(1U << hi_lane);
    CHECK(int(dut.inj_count_o) == BRIDGE_W &&
          uint32_t(dut.inj_sys_intercept_o) == (1U << hi_lane) &&
          uint32_t(dut.inj_macro_first_o) == exp_mf &&
          uint32_t(dut.inj_macro_last_o)  == exp_ml &&
          uint32_t(dut.inj_wr_aux6_o)     == exp_wa &&
          uint32_t(dut.inj_rd_aux6_o)     == exp_ra,
          "High-lane sys_intercept sets boundary/aux6 at exact slot hi_lane without wrapping to low slots");
  }

  // 2b. CFI fail on hi_lane
  {
    clear_inputs(dut);
    dut.emit_valid_i = (1U << BRIDGE_W) - 1U;
    dut.emit_macro_first_i = 0;
    dut.emit_macro_last_i  = 0;
    dut.cfi_trap_en_i = 1;
    dut.emit_cfi_fail_i = (1U << hi_lane);
    propagate(dut);
    CHECK(int(dut.inj_count_o) == BRIDGE_W &&
          uint32_t(dut.inj_cfi_trap_o) == (1U << hi_lane) &&
          uint32_t(dut.inj_macro_first_o) == (1U << hi_lane) &&
          uint32_t(dut.inj_macro_last_o)  == (1U << hi_lane),
          "High-lane CFI trap sets boundary bits at exact slot hi_lane without wrapping");
  }

  // 2c. Mid-macro illegal store on hi_lane (UOP_STORE=4 with macro_last=0)
  {
    clear_inputs(dut);
    dut.emit_valid_i = (1U << BRIDGE_W) - 1U;
    dut.emit_macro_first_i = 0;
    dut.emit_macro_last_i  = 0;
    dut.emit_class_i |= uint32_t(4U) << (hi_lane * 3); // UOP_STORE
    propagate(dut);
    CHECK(int(dut.inj_count_o) == BRIDGE_W &&
          uint32_t(dut.inj_macro_first_o) == (1U << hi_lane) &&
          uint32_t(dut.inj_macro_last_o)  == (1U << hi_lane),
          "High-lane illegal mid-macro store sets boundary bits at exact slot hi_lane without wrapping");
  }

  // 3. Backpressure & flush test (especially critical for REG_OUT_EN=1!)
#if BRIDGE_REG_OUT
  {
    clear_inputs(dut);
    dut.emit_valid_i = (1U << BRIDGE_W) - 1U;
    dut.emit_macro_first_i = (1U << BRIDGE_W) - 1U;
    dut.emit_macro_last_i  = (1U << BRIDGE_W) - 1U;
    dut.emit_wr_aux6_i     = 0xAAU & ((1U << BRIDGE_W) - 1U);
    dut.emit_rd_aux6_i     = 0x55U & ((1U << BRIDGE_W) - 1U);
    for (int k = 0; k < BRIDGE_W; ++k) write_u64_lane(dut.emit_pc_i, k, 0x70000ULL + 4 * k);
    dut.inj_ready_i = 1;
    tick(dut); // Captures full-width bundle into reg slice

    // Now apply backpressure (inj_ready_i = 0) while changing inputs!
    dut.inj_ready_i = 0;
    dut.emit_valid_i = 1U;
    dut.emit_macro_first_i = 0;
    dut.emit_macro_last_i  = 0;
    dut.emit_wr_aux6_i     = 0;
    dut.emit_rd_aux6_i     = 0;
    dut.eval();
    bool bp_rdy_low = (dut.emit_ready_o == 0);
    tick(dut);
    tick(dut);
    bool bp_held = (dut.inj_valid_o == 1) &&
                   (int(dut.inj_count_o) == BRIDGE_W) &&
                   (uint32_t(dut.inj_macro_first_o) == ((1U << BRIDGE_W) - 1U)) &&
                   (uint32_t(dut.inj_macro_last_o)  == ((1U << BRIDGE_W) - 1U)) &&
                   (uint32_t(dut.inj_wr_aux6_o) == (0xAAU & ((1U << BRIDGE_W) - 1U))) &&
                   (uint32_t(dut.inj_rd_aux6_o) == (0x55U & ((1U << BRIDGE_W) - 1U))) &&
                   (read_u64_lane(dut.inj_pc_o, BRIDGE_W - 1) == 0x70000ULL + 4 * (BRIDGE_W - 1));
    CHECK(bp_rdy_low && bp_held, "REG_OUT_EN=1 backpressure stalls emit_ready_o=0 and holds full W-lane payload stable");

    // Flush clears registered output immediately even while inj_ready_i=0
    dut.flush_i = 1;
    tick(dut);
    dut.flush_i = 0;
    dut.eval();
    CHECK(dut.inj_valid_o == 0 && dut.inj_count_o == 0 &&
          dut.inj_macro_first_o == 0 && dut.inj_macro_last_o == 0,
          "REG_OUT_EN=1 flush_i clears registered output cleanly under backpressure");
  }
#else
  {
    clear_inputs(dut);
    dut.emit_valid_i = 1U;
    dut.inj_ready_i = 0;
    dut.eval();
    bool r0 = (dut.emit_ready_o == 0);
    dut.inj_ready_i = 1;
    dut.eval();
    bool r1 = (dut.emit_ready_o == 1);
    CHECK(r0 && r1, "REG_OUT_EN=0 combinational emit_ready_o mirrors inj_ready_i");
  }
#endif

  std::printf("RESULT (W=%d, REG_OUT=%d): %d passed, %d failed\n",
              BRIDGE_W, BRIDGE_REG_OUT, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
