// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v52_base_rf_wrap.cpp -- Directed Test (`[P3-NEW-1]`):
//   Base FPGA 32-bit BSRAM `guest_epoch_q` Wraparound 512-Cycle Scrub (`-GEPOCH_WRAP_MAX=4`)
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>

#include "verilated.h"
#include "Vtb_v52_base_rf_wrap.h"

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

struct BaseRfHarness {
  Vtb_v52_base_rf_wrap dut;

  BaseRfHarness() {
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

  void write_w1(uint8_t bank, uint8_t reg, uint64_t val) {
    dut.rf_wb_p1_we_i   = 1;
    dut.rf_wb_p1_bank_i = bank & 0xF;
    dut.rf_wb_p1_addr_i = reg & 0x1F;
    dut.rf_wb_p1_data_i = val;
    tick();
    dut.rf_wb_p1_we_i   = 0;
  }

  void guest_flush() {
    dut.chim_guest_flush_i = 1;
    tick();
    dut.chim_guest_flush_i = 0;
  }

  void slow_read_pair(uint8_t b1, uint8_t r1, uint8_t b2, uint8_t r2,
                      uint64_t& v1_out, uint64_t& v2_out) {
    dut.in_guest_pipe_i   = 0;
    dut.slow_rf_re_i      = 1;
    dut.slow_rf_r1_bank_i = b1 & 0xF;
    dut.slow_rf_r1_i      = r1 & 0x1F;
    dut.slow_rf_r2_bank_i = b2 & 0xF;
    dut.slow_rf_r2_i      = r2 & 0x1F;
    tick();
    dut.slow_rf_re_i      = 0;
    dut.eval();
    v1_out = dut.rs1_val_o;
    v2_out = dut.rs2_val_o;
  }

  void pipe_read_4(uint8_t b0, uint8_t r0a, uint8_t r0b,
                   uint8_t b1, uint8_t r1a, uint8_t r1b,
                   uint64_t& o0a, uint64_t& o0b, uint64_t& o1a, uint64_t& o1b) {
    dut.in_guest_pipe_i     = 1;
    dut.fe_pipe_valid_i     = 1;
    dut.fe_pipe_insn32_i    = rv_add(16, r0a, r0b);
    dut.p0_r1_bank_i        = b0 & 0xF;
    dut.p0_r2_bank_i        = b0 & 0xF;
    dut.fe_pipe_p1_valid_i  = 1;
    dut.fe_pipe_p1_insn32_i = rv_add(17, r1a, r1b);
    dut.p1_r1_bank_i        = b1 & 0xF;
    dut.p1_r2_bank_i        = b1 & 0xF;
    tick();
    dut.fe_pipe_valid_i     = 0;
    dut.fe_pipe_p1_valid_i  = 0;
    tick();
    dut.eval();
    o0a = dut.np_rs1_fwd_o;
    o0b = dut.np_rs2_fwd_o;
    o1a = dut.np_p1_rs1_fwd_o;
    o1b = dut.np_p1_rs2_fwd_o;
    dut.in_guest_pipe_i = 0;
    tick();
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  BaseRfHarness h;
  h.reset();

  std::printf("\n=== [Test 7 / P3-NEW-1] Base FPGA mcu_id_rf_stage Epoch Wraparound Scrub (EPOCH_WRAP_MAX=4) ===\n");

  CHECK(h.dut.rf_scrub_busy_o == 0, "Post-reset rf_scrub_busy_o == 0 (epoch 1)");

  // Write secrets into Bank 2 (W0 + W1) & Bank 15 at epoch 1!
  constexpr uint64_t SECRET_W0 = 0x00000000CAFEBABEULL;
  constexpr uint64_t SECRET_W1 = 0xDEADBEEFCAFEBABEULL;
  constexpr uint64_t SECRET_B15= 0x5555666677778888ULL;
  constexpr uint64_t HOST_VAL  = 0x1122334455667788ULL;
  h.write_w0(0,  5, HOST_VAL);
  h.write_w0(2,  5, SECRET_W0);
  h.write_w1(2,  6, SECRET_W1);
  h.write_w0(15, 31, SECRET_B15);

  uint64_t v1 = 0, v2 = 0, v3 = 0, v4 = 0;
  h.slow_read_pair(2, 5, 2, 6, v1, v2);
  CHECK(v1 == SECRET_W0 && v2 == SECRET_W1,
        "Epoch 1 writes to Bank 2 r5 (W0=0xCAFEBABE) & r6 (W1) read back exact before flushes");
  h.slow_read_pair(15, 31, 0, 5, v1, v2);
  CHECK(v1 == SECRET_B15 && v2 == HOST_VAL,
        "Epoch 1 writes to Bank 15 r31 & Host Bank 0 r5 read back exact");

  // Flushes 1, 2, 3: epoch 1->2->3->4 (no wraparound scrub yet!)
  h.guest_flush(); // epoch 1 -> 2
  CHECK(h.dut.rf_scrub_busy_o == 0, "Flush 1 (epoch 1->2): no scrub yet");
  h.slow_read_pair(2, 5, 2, 6, v1, v2);
  CHECK(v1 == 0ULL && v2 == 0ULL, "Epoch 2: unwritten Bank 2 r5/r6 return exact 0");

  h.guest_flush(); // epoch 2 -> 3
  CHECK(h.dut.rf_scrub_busy_o == 0, "Flush 2 (epoch 2->3): no scrub yet");
  h.guest_flush(); // epoch 3 -> 4
  CHECK(h.dut.rf_scrub_busy_o == 0, "Flush 3 (epoch 3->4): no scrub yet");

  // Host preloads Bank 2 r0 right before Flush 4 (wraparound!) -> MUST survive scrub!
  constexpr uint64_t PRELOAD_R0 = 0x0000000012345678ULL;
  h.write_w0(2, 0, PRELOAD_R0, true);

  // Flush 4: epoch 4 == EPOCH_WRAP_MAX -> wraps to epoch 1 AND asserts 512-cycle deterministic scrub!
  // [A0-P3-01]: Host M-mode (in_guest_pipe_i==0) is NOT stalled (np_id_lu_o==0); Guest pipe IS stalled (np_id_lu_o==1)!
  h.guest_flush();
  bool host_nonblock_ok = (h.dut.rf_scrub_busy_o == 1 && h.dut.np_id_lu_o == 0 && h.dut.fe_pipe_ready_o == 0);
  h.dut.in_guest_pipe_i = 1;
  h.dut.eval();
  bool guest_block_ok = (h.dut.rf_scrub_busy_o == 1 && h.dut.np_id_lu_o == 1 && h.dut.fe_pipe_ready_o == 0);
  h.dut.in_guest_pipe_i = 0;
  h.dut.eval();
  CHECK(host_nonblock_ok && guest_block_ok,
        "Flush 4 (epoch 4->1 wrap): rf_scrub_busy_o=1, Host non-blocking (lu=0), Guest stalled (lu=1, fe_ready=0)");

  int scrub_cyc = 0;
  for (int t = 0; t < 600 && h.dut.rf_scrub_busy_o; ++t) {
    scrub_cyc++;
    h.tick();
  }
  std::printf("  [INFO] P3-NEW-1 wraparound scrub cycles = %d (expected 512)\n", scrub_cyc);
  CHECK(scrub_cyc == 512 && h.dut.rf_scrub_busy_o == 0,
        "Wraparound BSRAM epoch scrub completes in exact 512 cycles");

  // Now at wrapped epoch 1: ALL stale epoch-1 secrets across W0/W1 and all 4 read ports MUST return exact 0!
  h.slow_read_pair(2, 5, 2, 6, v1, v2);
  std::printf("  [INFO] P3-NEW-1 wrapped epoch 1 slow reads: b2.r5=0x%016llx b2.r6=0x%016llx\n",
              (unsigned long long)v1, (unsigned long long)v2);
  CHECK(v1 == 0ULL && v2 == 0ULL,
        "Wrapped epoch 1: unwritten Bank 2 r5 (W0) & r6 (W1) return exact 0 (ZERO stale epoch alias!)");

  h.pipe_read_4(2, 5, 6, 15, 31, 5, v1, v2, v3, v4);
  CHECK(v1 == 0ULL && v2 == 0ULL && v3 == 0ULL && v4 == 0ULL,
        "Wrapped epoch 1: all 4 pipe read ports (P0.rs1/rs2, P1.rs1/rs2) return exact 0 across Banks 2 & 15");

  // Host preload (Bank 2 r0) & Host Bank 0 r5 MUST survive intact!
  h.slow_read_pair(2, 0, 0, 5, v1, v2);
  CHECK(v1 == PRELOAD_R0 && v2 == HOST_VAL,
        "Wrapped epoch 1: Host preload (Bank 2 r0) & Host Bank 0 r5 survive wraparound scrub intact");

  // Fresh write at wrapped epoch 1 works cleanly!
  constexpr uint64_t FRESH_VAL = 0x00000000ABCD1234ULL;
  h.write_w0(2, 5, FRESH_VAL);
  h.slow_read_pair(2, 5, 2, 6, v1, v2);
  CHECK(v1 == FRESH_VAL && v2 == 0ULL,
        "Wrapped epoch 1: fresh write to Bank 2 r5 returns 0xABCD1234 while unwritten r6 stays 0");

  std::printf("\n[V52_REDTEAM_BASE_RF_WRAP] SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
