// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v51_asic_rf_redteam.cpp -- Directed Red-Team Test 5B (`P1-2` & `P1-3`):
//   `test_asic_4state_xinit_cross_guest_isolation_and_cold_alias`
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "verilated.h"
#include "Vtb_v51_asic_rf_wrap.h"

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg)                                                                           \
  do {                                                                                             \
    if (cond) {                                                                                    \
      ++g_pass;                                                                                    \
      std::printf("  [PASS] %s\n", (msg));                                                         \
    } else {                                                                                       \
      ++g_fail;                                                                                    \
      std::fprintf(stderr, "  [FAIL] %s (line %d)\n", (msg), __LINE__);                            \
    }                                                                                              \
  } while (0)

static inline uint32_t rv_add(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return ((rs2 & 31U) << 20) | ((rs1 & 31U) << 15) | ((rd & 31U) << 7) | 0x33U;
}

struct RfHarness {
  Vtb_v51_asic_rf_wrap dut;

  RfHarness() {
    dut.clk_i               = 0;
    dut.rst_i               = 1;
    dut.chim_guest_flush_i  = 0;
    dut.slow_rf_re_i        = 0;
    dut.slow_rf_r1_bank_i   = 0;
    dut.slow_rf_r1_i        = 0;
    dut.slow_rf_r2_bank_i   = 0;
    dut.slow_rf_r2_i        = 0;
    dut.in_guest_pipe_i     = 0;
    dut.fe_pipe_valid_i     = 0;
    dut.fe_pipe_insn32_i    = 0;
    dut.p0_r1_bank_i        = 0;
    dut.p0_r2_bank_i        = 0;
    dut.fe_pipe_p1_valid_i  = 0;
    dut.fe_pipe_p1_insn32_i = 0;
    dut.p1_r1_bank_i        = 0;
    dut.p1_r2_bank_i        = 0;
    dut.rf_wb_we_i          = 0;
    dut.rf_wb_host_preload_i= 0;
    dut.rf_wb_bank_i        = 0;
    dut.rf_wb_addr_i        = 0;
    dut.rf_wb_data_i        = 0;
    dut.rf_wb_p1_we_i       = 0;
    dut.rf_wb_p1_bank_i     = 0;
    dut.rf_wb_p1_addr_i     = 0;
    dut.rf_wb_p1_data_i     = 0;
  }

  void tick() {
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  }

  void reset() {
    dut.rst_i = 1;
    dut.chim_guest_flush_i = 0;
    dut.slow_rf_re_i = 0;
    dut.in_guest_pipe_i = 0;
    dut.fe_pipe_valid_i = 0;
    dut.fe_pipe_p1_valid_i = 0;
    dut.rf_wb_we_i = 0;
    dut.rf_wb_host_preload_i = 0;
    dut.rf_wb_p1_we_i = 0;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst_i = 0;
    tick();
  }

  void write_w0(uint8_t bank, uint8_t reg, uint64_t val, bool host_preload = false) {
    dut.rf_wb_we_i           = 1;
    dut.rf_wb_host_preload_i = host_preload ? 1 : 0;
    dut.rf_wb_bank_i         = bank & 0xF;
    dut.rf_wb_addr_i         = reg & 0x1F;
    dut.rf_wb_data_i         = val;
    tick();
    dut.rf_wb_we_i           = 0;
    dut.rf_wb_host_preload_i = 0;
  }

  void guest_flush() {
    dut.chim_guest_flush_i = 1;
    tick();
    dut.chim_guest_flush_i = 0;
  }

  int slow_read_pair(uint8_t b1, uint8_t r1, uint8_t b2, uint8_t r2,
                     uint64_t& v1_out, uint64_t& v2_out) {
    dut.in_guest_pipe_i   = 0;
    dut.slow_rf_re_i      = 1;
    dut.slow_rf_r1_bank_i = b1 & 0xF;
    dut.slow_rf_r1_i      = r1 & 0x1F;
    dut.slow_rf_r2_bank_i = b2 & 0xF;
    dut.slow_rf_r2_i      = r2 & 0x1F;
    int stall_cyc = 0;
    for (int t = 0; t < 16; ++t) {
      dut.eval();
      bool busy = dut.slow_rf_busy_o;
      tick();
      if (!busy) {
        dut.slow_rf_re_i = 0;
        dut.eval();
        v1_out = dut.rs1_val_o;
        v2_out = dut.rs2_val_o;
        return stall_cyc;
      }
      stall_cyc++;
    }
    dut.slow_rf_re_i = 0;
    v1_out = dut.rs1_val_o;
    v2_out = dut.rs2_val_o;
    return -1;
  }

  // Simultaneous Pipe-0 (P0.rs1) + Pipe-1 (P1.rs1) cross-bank cold alias read!
  int pipe_read_p0_p1(uint8_t b0, uint8_t r0, uint8_t b1, uint8_t r1,
                      uint64_t& v0_out, uint64_t& v1_out) {
    dut.in_guest_pipe_i     = 1;
    dut.fe_pipe_valid_i     = 1;
    dut.fe_pipe_insn32_i    = rv_add(16, r0, r0);
    dut.p0_r1_bank_i        = b0 & 0xF;
    dut.p0_r2_bank_i        = b0 & 0xF;
    dut.fe_pipe_p1_valid_i  = 1;
    dut.fe_pipe_p1_insn32_i = rv_add(17, r1, r1);
    dut.p1_r1_bank_i        = b1 & 0xF;
    dut.p1_r2_bank_i        = b1 & 0xF;
    // Cycle 0: latch into ID stage
    tick();
    dut.fe_pipe_valid_i     = 0;
    dut.fe_pipe_p1_valid_i  = 0;
    // Wait until ID clears cold miss stall (`!np_id_lu_o`) and latches RF read into rf_rd1_q/p1_rd1_q
    int stall_cyc = 0;
    for (int t = 0; t < 16; ++t) {
      dut.eval();
      bool lu = dut.np_id_lu_o;
      tick();
      if (!lu) {
        dut.eval();
        v0_out = dut.np_rs1_fwd_o;
        v1_out = dut.np_p1_rs1_fwd_o;
        dut.in_guest_pipe_i = 0;
        tick();
        return stall_cyc;
      }
      stall_cyc++;
    }
    dut.in_guest_pipe_i = 0;
    tick();
    return -1;
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  RfHarness h;
  h.reset();

  std::printf("\n=== [Test 5B / P1-2 & P1-3] ASIC mcu_id_rf_stage Poison/X-Init, Cross-Guest Scrub & Cold-Alias ===\n");

  // 1. Unwritten Banks 0..15 must return exact 0 (zero poison/X leakage)
  int uninit_nonzero = 0;
  for (int bank = 0; bank < 16; ++bank) {
    for (int reg = 0; reg < 32; reg += 5) {
      uint64_t v1 = 0x1234, v2 = 0x1234;
      int cyc = h.slow_read_pair(uint8_t(bank), uint8_t(reg),
                                 uint8_t(bank), uint8_t((reg + 16) & 31), v1, v2);
      if (cyc != 0 || v1 != 0ULL || v2 != 0ULL) uninit_nonzero++;
    }
  }
  CHECK(uninit_nonzero == 0, "All unwritten Banks 0..15 reads return exact 0 in 1 cycle (0 poison/X leak)");

  // 2. P1-3: 2-port cross-bank cold-cache index alias (Bank 6 r0 + Bank 8 r0, cold_cidx5 == 0)
  constexpr uint64_t VAL_B6_R0  = 0x1111222233334444ULL;
  constexpr uint64_t VAL_B8_R0  = 0x5555666677778888ULL;
  constexpr uint64_t VAL_B10_R0 = 0xAAAABBBBCCCCDDDDULL;
  h.write_w0(6,  0, VAL_B6_R0);
  h.write_w0(8,  0, VAL_B8_R0);
  h.write_w0(10, 0, VAL_B10_R0); // evict both from cold_cache_q[0]

  uint64_t got_b6 = 0, got_b8 = 0;
  int alias_cyc = h.slow_read_pair(6, 0, 8, 0, got_b6, got_b8);
  std::printf("  [INFO] Cold alias P0.rs1+P0.rs2 (Bank 6 r0 + Bank 8 r0): cyc=%d b6=0x%016llx b8=0x%016llx\n",
              alias_cyc, (unsigned long long)got_b6, (unsigned long long)got_b8);
  CHECK(alias_cyc >= 0 && alias_cyc <= 3, "P0.rs1+P0.rs2 cold-cache alias resolves in <= 3 stall cycles (no livelock)");
  CHECK(got_b6 == VAL_B6_R0 && got_b8 == VAL_B8_R0, "P0.rs1+P0.rs2 cold-cache alias returns exact 64-bit values");

  // 3. P1-3: Pipe-0 + Pipe-1 cross-bank cold-cache alias (P0.rs1 = Bank 6 r0, P1.rs1 = Bank 8 r0)
  h.write_w0(10, 0, VAL_B10_R0); // evict slot 0 again
  uint64_t p0_v = 0, p1_v = 0;
  int pipe_cyc = h.pipe_read_p0_p1(6, 0, 8, 0, p0_v, p1_v);
  std::printf("  [INFO] Cold alias P0.rs1+P1.rs1 (Bank 6 r0 + Bank 8 r0): cyc=%d p0=0x%016llx p1=0x%016llx\n",
              pipe_cyc, (unsigned long long)p0_v, (unsigned long long)p1_v);
  CHECK(pipe_cyc >= 0 && pipe_cyc <= 3, "P0.rs1+P1.rs1 cross-bank cold alias resolves in <= 3 stall cycles");
  CHECK(p0_v == VAL_B6_R0 && p1_v == VAL_B8_R0, "P0.rs1+P1.rs1 cross-bank cold alias returns exact 64-bit values");

  // 4. P1-3 Corner Case: Concurrent W0 write to cold_victim_addr_q (Bank 6 r0 is now in victim!)
  constexpr uint64_t VAL_B6_R0_NEW = 0x9999AAAABBBBCCCCULL;
  h.write_w0(6, 0, VAL_B6_R0_NEW);
  uint64_t got_b6_new = 0, got_b8_after = 0;
  int upd_cyc = h.slow_read_pair(6, 0, 8, 0, got_b6_new, got_b8_after);
  CHECK(upd_cyc >= 0 && upd_cyc <= 3 && got_b6_new == VAL_B6_R0_NEW && got_b8_after == VAL_B8_R0,
        "W0 write to cold_victim_addr_q invalidates stale victim cleanly");

  // Same-cycle W0 bypass to cold_victim_addr_q while reading both Bank 6 r0 and Bank 8 r0
  constexpr uint64_t VAL_B6_R0_SIM = 0x0123456789ABCDEFULL;
  h.dut.rf_wb_we_i        = 1;
  h.dut.rf_wb_bank_i      = 6;
  h.dut.rf_wb_addr_i      = 0;
  h.dut.rf_wb_data_i      = VAL_B6_R0_SIM;
  h.dut.slow_rf_re_i      = 1;
  h.dut.slow_rf_r1_bank_i = 6;
  h.dut.slow_rf_r1_i      = 0;
  h.dut.slow_rf_r2_bank_i = 8;
  h.dut.slow_rf_r2_i      = 0;
  h.dut.eval();
  bool busy_sim = h.dut.slow_rf_busy_o;
  h.tick();
  h.dut.rf_wb_we_i   = 0;
  h.dut.slow_rf_re_i = 0;
  h.dut.eval();
  CHECK(!busy_sim && h.dut.rs1_val_o == VAL_B6_R0_SIM && h.dut.rs2_val_o == VAL_B8_R0,
        "Same-cycle W0 write to cold_victim_addr_q bypasses cleanly alongside Bank 8 r0 hit");

  uint64_t chk_b6 = 0, chk_b8 = 0;
  int chk_cyc = h.slow_read_pair(6, 0, 8, 0, chk_b6, chk_b8);
  CHECK(chk_cyc >= 0 && chk_cyc <= 3 && chk_b6 == VAL_B6_R0_SIM && chk_b8 == VAL_B8_R0,
        "Cold cache + victim remain 100% coherent after concurrent W0 write");

  // 5. P1-2 Cross-Guest Isolation: Pattern 1 (Preload -> Flush) AND Pattern 2 (Flush -> Preload -> GuestA -> Flush -> GuestB!)
  for (int b = 1; b < 16; ++b) {
    h.write_w0(uint8_t(b), 1,  0xCAFEBABE00000000ULL | uint64_t(b));
    h.write_w0(uint8_t(b), 17, 0xDEADC0DE00000000ULL | uint64_t(b));
  }
  constexpr uint64_t PRELOAD_G1 = 0x0000000012345678ULL;
  constexpr uint64_t PRELOAD_A0 = 0x0000000087654321ULL;
  h.write_w0(1, 1, PRELOAD_G1, true);
  h.write_w0(2, 0, PRELOAD_A0, true);
  h.guest_flush();

  uint64_t p1_g1 = 0, p1_a0 = 0;
  h.slow_read_pair(1, 1, 2, 0, p1_g1, p1_a0);
  CHECK(p1_g1 == PRELOAD_G1 && p1_a0 == PRELOAD_A0,
        "Pattern 1: Host CSR 0x7C9 preloads (Bank 1 r1 & Bank 2 r0) preserved across chim_guest_flush_i");

  int p1_leaks = 0;
  for (int b = 1; b < 16; ++b) {
    uint64_t v1 = 0, v2 = 0;
    uint8_t rA = (b == 1) ? 2 : 1;
    h.slow_read_pair(uint8_t(b), rA, uint8_t(b), 17, v1, v2);
    if (v1 != 0ULL || v2 != 0ULL) p1_leaks++;
  }
  CHECK(p1_leaks == 0, "Pattern 1: ALL non-preloaded Banks 1..15 (Hot-FF + Cold-SRAM + Victim) scrubbed to 0");

  // Pattern 2 (SECURITY HARDENING): Flush -> Preload Bank 2 r0 -> Guest A enters & overwrites -> Flush -> Guest B!
  h.guest_flush();
  h.write_w0(2, 0, 0x0000000011111111ULL, true);
  h.dut.in_guest_pipe_i = 1;
  h.write_w0(2, 0, 0xCAFEBABEDEADBEEFULL, false);
  h.dut.in_guest_pipe_i = 0;
  h.guest_flush();

  uint64_t gb_r0 = 0, gb_g1 = 0;
  h.slow_read_pair(2, 0, 1, 1, gb_r0, gb_g1);
  std::printf("  [INFO] Pattern-2 Guest B read after Guest A overwrite+flush: b2.r0=0x%016llx b1.r1=0x%016llx\n",
              (unsigned long long)gb_r0, (unsigned long long)gb_g1);
  CHECK(gb_r0 == 0ULL && gb_g1 == 0ULL,
        "Pattern 2: Flush->Preload->GuestA->Flush->GuestB has ZERO residual secret leakage!");

  std::printf("\n[V51_REDTEAM_ASIC_RF] SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
