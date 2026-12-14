// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_a0_soc_bus_cdc.cpp -- Directed Verilator Verification Suite for [A0-P2-01]:
//   Mode 1 (-DTEST_SMARTHUB): `tang_axi4_smart_hub.sv`
//     1. 4-beat (ARLEN=3) read timeout (pre-beat0, mid-burst, ARREADY-stall):
//        exact ARLEN+1 beats, RRESP=SLVERR, RLAST=1 ONLY on final beat (even
//        under RREADY=0 backpressure), + post-timeout slave quarantine draining
//        late orphaned multi-beat R responses without hijacking the next read!
//     2. Write timeout (normal BVALID-stall + split AW-before-W WREADY-stall):
//        stable BVALID/BRESP=SLVERR under BREADY=0 backpressure + post-timeout
//        slave quarantine draining late orphaned BVALID without hijacking the
//        next write!
//     3. SLV2 (BootROM WB bridge) multi-beat error (Beat 0 fault & Beat 1 fault)
//        + ERR_SLAVE unmapped / illegal multi-beat MMIO: exact ARLEN+1 beats,
//        RLAST=1 ONLY on final beat, zero spurious WB strobes after fault!
//   Mode 2 (-DTEST_DDR3_CDC): `tang_ddr3_subsys.sv` (-DGOWIN_DDR3_EMIF)
//     Compiled & run with BOTH `--x-initial 0` AND `--x-initial 1`!
//     4. Power-on X-immunity (`cdc_req_tog_q` reset -> zero X-lockup & zero
//        phantom transactions), mid-flight soft-reset (`rst_i` while
//        `cdc_busy_q == 1`, across 1/4/12-cycle pulses & read/write ops -> zero
//        stale `ddr_rdata_q` hijack!), and `ddr_ui_rst` recalibration while
//        `rst_i == 0` (at both `tog==1` idle & mid-flight -> zero phantom op &
//        zero toggle desync!).
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "verilated.h"

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg)                                                   \
  do {                                                                     \
    if (cond) {                                                            \
      ++g_pass;                                                            \
      std::printf("  [PASS] %s\n", (msg));                                 \
    } else {                                                               \
      ++g_fail;                                                            \
      std::fprintf(stderr, "  [FAIL] %s\n", (msg));                        \
    }                                                                      \
  } while (0)

#ifdef TEST_SMARTHUB
#include "Vtang_axi4_smart_hub.h"

struct HubHarness {
  Vtang_axi4_smart_hub dut;

  HubHarness() {
    dut.clk_i = 0;
    dut.rst_i = 1;
    dut.clear_ctrs_i = 0;
    clear_inputs();
    dut.eval();
  }

  void clear_inputs() {
    dut.m0_arvalid_i = 0;
    dut.m0_araddr_i  = 0;
    dut.m0_arlen_i   = 0;
    dut.m0_rready_i  = 1;

    dut.m1_arvalid_i = 0;
    dut.m1_araddr_i  = 0;
    dut.m1_arlen_i   = 0;
    dut.m1_rready_i  = 1;

    dut.m1_awvalid_i = 0;
    dut.m1_awaddr_i  = 0;
    dut.m1_wvalid_i  = 0;
    dut.m1_wdata_i   = 0;
    dut.m1_wstrb_i   = 0xFF;
    dut.m1_wlast_i   = 1;
    dut.m1_bready_i  = 1;

    dut.m2_arvalid_i = 0;
    dut.m2_araddr_i  = 0;
    dut.m2_rready_i  = 1;

    dut.s0_arready_i      = 0;
    dut.s0_rvalid_i       = 0;
    dut.s0_rdata_i        = 0;
    dut.s0_rresp_i        = 0;
    dut.s0_rlast_i        = 0;
    dut.s0_rid_i          = 0;
    dut.s0_fill256_valid_i = 0;
    for (int i = 0; i < 8; ++i) dut.s0_fill256_data_i[i] = 0;

    dut.s0_awready_i = 0;
    dut.s0_wready_i  = 0;
    dut.s0_bvalid_i  = 0;
    dut.s0_bresp_i   = 0;
    dut.s0_bid_i     = 0;

    dut.s1_arready_i = 0;
    dut.s1_rvalid_i  = 0;
    dut.s1_rdata_i   = 0;
    dut.s1_rresp_i   = 0;
    dut.s1_rlast_i   = 0;
    dut.s1_rid_i     = 0;
    dut.s1_awready_i = 0;
    dut.s1_wready_i  = 0;
    dut.s1_bvalid_i  = 0;
    dut.s1_bresp_i   = 0;

    dut.bram_wb_ack_i = 0;
    dut.bram_wb_err_i = 0;
    dut.bram_wb_dat_i = 0;

    dut.fl_stall_i    = 0;
    dut.clint_ack_i   = 0;
    dut.clint_dat_i   = 0;
    dut.con_ack_i     = 0;
    dut.con_err_i     = 0;
    dut.con_dat_i     = 0;
    dut.lcd_ack_i     = 0;
    dut.lcd_err_i     = 0;
    dut.lcd_dat_i     = 0;
    dut.gpio_ack_i    = 0;
    dut.gpio_err_i    = 0;
    dut.gpio_dat_i    = 0;
    dut.ws_ack_i      = 0;
    dut.ws_err_i      = 0;
    dut.ws_dat_i      = 0;
    dut.fl_ack_i      = 0;
    dut.fl_err_i      = 0;
    dut.fl_dat_i      = 0;
    dut.l0_mmio_ack_i = 0;
    dut.l0_mmio_dat_i = 0;
  }

  void tick() {
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
  }

  void reset(int cycles = 4) {
    clear_inputs();
    dut.rst_i = 1;
    for (int i = 0; i < cycles; ++i) tick();
    dut.rst_i = 0;
    dut.eval();
  }
};

// Test 1A + 1B: M0 4-beat (ARLEN=3) read timeout on SLV0 + post-timeout orphan quarantine
static void test_rd_timeout_and_quarantine() {
  HubHarness h;
  h.reset();

  // M0 issues ARLEN=3 read to SLV0 (0x4000_0000). SLV0 accepts AR immediately, then stalls!
  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x40000000ULL;
  h.dut.m0_arlen_i   = 3;
  h.dut.m0_rready_i  = 1;
  h.dut.s0_arready_i = 1;
  h.dut.eval();

  bool ar_seen_s0 = false;
  for (int cyc = 0; cyc < 8; ++cyc) {
    if (h.dut.s0_arvalid_o && h.dut.s0_arready_i) ar_seen_s0 = true;
    bool m0_ar_hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
    h.tick();
    if (m0_ar_hs) {
      h.dut.m0_arvalid_i = 0;
      h.dut.eval();
    }
    if (ar_seen_s0 && !h.dut.m0_arvalid_i) break;
  }
  h.dut.s0_arready_i = 0;
  h.dut.eval();
  CHECK(ar_seen_s0 && !h.dut.m0_arvalid_i,
        "1A.1: M0 ARLEN=3 AR accepted by SLV0 before slave hang");

  // Wait for timeout & collect ALL M0 R beats while injecting RREADY=0 wait states!
  int beats = 0;
  bool early_rlast = false;
  bool bad_rresp = false;
  bool bad_rdata = false;
  bool rvalid_unstable = false;
  int stall_cyc = 0;

  for (int cyc = 0; cyc < 80; ++cyc) {
    // Inject backpressure on Beat 1 (2 cycles) and Beat 3 (2 cycles)
    bool hold_bp = ((beats == 1 || beats == 3) && (stall_cyc < 2));
    h.dut.m0_rready_i = hold_bp ? 0 : 1;
    h.dut.eval();

    if (h.dut.m0_rvalid_o) {
      if (hold_bp) {
        uint64_t saved_data = h.dut.m0_rdata_o;
        uint8_t saved_resp  = h.dut.m0_rresp_o;
        uint8_t saved_last  = h.dut.m0_rlast_o;
        stall_cyc++;
        h.tick();
        if (!h.dut.m0_rvalid_o || h.dut.m0_rdata_o != saved_data ||
            h.dut.m0_rresp_o != saved_resp || h.dut.m0_rlast_o != saved_last) {
          rvalid_unstable = true;
        }
        continue;
      } else {
        stall_cyc = 0;
        if (h.dut.m0_rresp_o != 2) bad_rresp = true; // AXI_RESP_SLVERR = 2'b10
        if (h.dut.m0_rdata_o != 0xDEAD713EDEAD713EULL) bad_rdata = true;
        if (beats < 3 && h.dut.m0_rlast_o) early_rlast = true;
        if (beats == 3 && !h.dut.m0_rlast_o) early_rlast = true;
        bool done = (h.dut.m0_rlast_o != 0);
        beats++;
        h.tick();
        if (done) break;
        continue;
      }
    }
    h.tick();
  }

  CHECK(beats == 4 && !early_rlast && !bad_rresp && !bad_rdata && !rvalid_unstable &&
            h.dut.timeout_alert_o == 1,
        "1A.2: M0 4-beat read timeout emits exact 4 SLVERR beats, RLAST ONLY on Beat 3, stable under RREADY=0");

  // Test 1B ([R2-A0-P2-01]): Permanently dead / still-quarantined slave Txn #2 (4-beat burst) & Txn #3
  // MUST fast-terminate with exact ARLEN+1 SLVERR beats (ZERO hang, ZERO SLV0 AR leak!) while
  // s0_rready_o=1 keeps sinking late orphans; post-orphan recovery read gets fresh SLV0 data!
  h.dut.m0_rready_i  = 1;
  h.dut.m1_rready_i  = 1;
  h.dut.s0_arready_i = 1;
  bool leaked_ar_during_q = false;
  bool orphan_sunk_ok = true;
  bool q_txn2_ok = false, q_txn3_ok = false;

  // Txn #2 while SLV0 is quarantined (4-beat ARLEN=3 on M1!)
  {
    h.dut.m1_arvalid_i = 1;
    h.dut.m1_araddr_i  = 0x40000100ULL;
    h.dut.m1_arlen_i   = 3;
    h.dut.eval();
    int beats = 0;
    bool ok = true;
    for (int i = 0; i < 24; ++i) {
      h.dut.eval();
      if (h.dut.s0_arvalid_o) leaked_ar_during_q = true;
      if (!h.dut.s0_rready_o) orphan_sunk_ok = false;
      bool ar_hs = (h.dut.m1_arvalid_i && h.dut.m1_arready_o);
      bool r_hs  = (h.dut.m1_rvalid_o  && h.dut.m1_rready_i);
      if (r_hs) {
        if (h.dut.m1_rresp_o != 2 || h.dut.m1_rdata_o != 0xDEAD713EDEAD713EULL) ok = false;
        if ((beats < 3 && h.dut.m1_rlast_o) || (beats == 3 && !h.dut.m1_rlast_o)) ok = false;
        beats++;
      }
      bool done = r_hs && (h.dut.m1_rlast_o != 0);
      h.tick();
      if (ar_hs) h.dut.m1_arvalid_i = 0;
      if (done) break;
    }
    h.dut.m1_arvalid_i = 0;
    q_txn2_ok = (beats == 4) && ok;
  }

  // Txn #3 while SLV0 is STILL permanently dead & quarantined (single-beat on M0!)
  {
    h.dut.m0_arvalid_i = 1;
    h.dut.m0_araddr_i  = 0x40000180ULL;
    h.dut.m0_arlen_i   = 0;
    h.dut.eval();
    int beats = 0;
    bool ok = true;
    for (int i = 0; i < 20; ++i) {
      h.dut.eval();
      if (h.dut.s0_arvalid_o) leaked_ar_during_q = true;
      if (!h.dut.s0_rready_o) orphan_sunk_ok = false;
      bool ar_hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
      bool r_hs  = (h.dut.m0_rvalid_o  && h.dut.m0_rready_i);
      if (r_hs) {
        if (h.dut.m0_rresp_o != 2 || h.dut.m0_rdata_o != 0xDEAD713EDEAD713EULL || !h.dut.m0_rlast_o) ok = false;
        beats++;
      }
      bool done = r_hs && (h.dut.m0_rlast_o != 0);
      h.tick();
      if (ar_hs) h.dut.m0_arvalid_i = 0;
      if (done) break;
    }
    h.dut.m0_arvalid_i = 0;
    q_txn3_ok = (beats == 1) && ok;
  }

  CHECK(q_txn2_ok && q_txn3_ok && !leaked_ar_during_q && orphan_sunk_ok,
        "1B.1: Quarantined dead-slave Read Txn #2 (4-beat) & #3 fast-terminate SLVERR w/ ZERO hang & ZERO SLV0 AR leak");

  // Now SLV0 wakes up and sends its 4 ORPHANED beats (0xBAAD_0000..0003, RLAST=0,0,0,1)
  bool leaked_r_to_masters = false;
  for (int b = 0; b < 4; ++b) {
    h.dut.s0_rvalid_i = 1;
    h.dut.s0_rdata_i  = 0xBAAD000000000000ULL | uint64_t(b);
    h.dut.s0_rresp_i  = 0;
    h.dut.s0_rlast_i  = (b == 3) ? 1 : 0;
    h.dut.s0_rid_i    = 0;
    h.dut.eval();
    if (h.dut.s0_arvalid_o) leaked_ar_during_q = true;
    if (h.dut.m0_rvalid_o || h.dut.m1_rvalid_o) leaked_r_to_masters = true;
    if (!h.dut.s0_rready_o) orphan_sunk_ok = false;
    h.tick();
  }
  h.dut.s0_rvalid_i = 0;
  h.dut.s0_rlast_i  = 0;
  h.dut.eval();

  CHECK(!leaked_ar_during_q && !leaked_r_to_masters && orphan_sunk_ok,
        "1B.2: Quarantine sinks all 4 orphaned R beats without master hijack and clears cleanly");

  // Now quarantine has cleared! Issue fresh post-recovery read on M1 -> must reach SLV0 & get exact data!
  h.dut.m1_arvalid_i = 1;
  h.dut.m1_araddr_i  = 0x40000100ULL;
  h.dut.m1_arlen_i   = 0;
  h.dut.m1_rready_i  = 1;
  h.dut.s0_arready_i = 1;
  h.dut.eval();
  bool m1_ar_seen = false;
  uint32_t m1_ar_addr = 0;
  for (int i = 0; i < 10; ++i) {
    h.dut.eval();
    bool m1_ar_hs = (h.dut.m1_arvalid_i && h.dut.m1_arready_o);
    bool s0_ar_hs = (h.dut.s0_arvalid_o && h.dut.s0_arready_i);
    if (s0_ar_hs) {
      m1_ar_seen = true;
      m1_ar_addr = h.dut.s0_araddr_o;
    }
    h.tick();
    if (m1_ar_hs) h.dut.m1_arvalid_i = 0;
    if (m1_ar_seen) break;
  }
  h.dut.m1_arvalid_i = 0;
  h.dut.s0_arready_i = 0;
  h.dut.eval();

  // SLV0 responds with fresh data for M1!
  h.dut.s0_rvalid_i = 1;
  h.dut.s0_rdata_i  = 0xCAFEBEEF12345678ULL;
  h.dut.s0_rresp_i  = 0;
  h.dut.s0_rlast_i  = 1;
  h.dut.s0_rid_i    = 1;
  h.dut.eval();

  bool m1_got_fresh = false;
  for (int i = 0; i < 8; ++i) {
    if (h.dut.s0_rvalid_i && h.dut.s0_rready_o) {
      h.tick();
      h.dut.s0_rvalid_i = 0;
      h.dut.s0_rlast_i  = 0;
      h.dut.eval();
    } else {
      h.tick();
    }
    if (h.dut.m1_rvalid_o) {
      if (h.dut.m1_rdata_o == 0xCAFEBEEF12345678ULL && h.dut.m1_rresp_o == 0 && h.dut.m1_rlast_o == 1) {
        m1_got_fresh = true;
      }
      h.tick();
      break;
    }
  }
  CHECK(m1_ar_seen && (m1_ar_addr == 0x00000100U) && m1_got_fresh,
        "1B.3: Post-quarantine M1 read granted cleanly and receives exact fresh SLV0 data");
}

// Test 1C: Mid-burst read timeout (SLV0 sends Beat 0 & Beat 1 OKAY, then hangs before Beat 2!)
static void test_rd_midburst_timeout() {
  HubHarness h;
  h.reset();

  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x40000400ULL;
  h.dut.m0_arlen_i   = 3;
  h.dut.m0_rready_i  = 1;
  h.dut.s0_arready_i = 1;
  h.dut.eval();

  for (int i = 0; i < 8; ++i) {
    bool m0_hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
    bool s0_hs = (h.dut.s0_arvalid_o && h.dut.s0_arready_i);
    h.tick();
    if (m0_hs) h.dut.m0_arvalid_i = 0;
    if (s0_hs) { h.dut.s0_arready_i = 0; break; }
  }
  h.dut.eval();

  // SLV0 returns Beat 0 and Beat 1 OKAY, then stalls forever!
  int total_beats = 0;
  int okay_beats = 0;
  int slverr_beats = 0;
  bool rlast_ok = true;

  for (int b = 0; b < 2; ++b) {
    h.dut.s0_rvalid_i = 1;
    h.dut.s0_rdata_i  = 0x1111000000000000ULL | uint64_t(b);
    h.dut.s0_rresp_i  = 0;
    h.dut.s0_rlast_i  = 0;
    h.dut.s0_rid_i    = 0;
    h.dut.eval();
    if (h.dut.m0_rvalid_o) {
      if (h.dut.m0_rresp_o == 0) okay_beats++;
      if (h.dut.m0_rlast_o) rlast_ok = false;
      total_beats++;
    }
    h.tick();
  }
  h.dut.s0_rvalid_i = 0;
  h.dut.eval();

  // Wait for timeout -> must emit EXACT 2 remaining beats (Beat 2 SLVERR RLAST=0, Beat 3 SLVERR RLAST=1)
  for (int cyc = 0; cyc < 60; ++cyc) {
    h.dut.eval();
    if (h.dut.m0_rvalid_o) {
      if (h.dut.m0_rresp_o == 2) slverr_beats++;
      if (total_beats < 3 && h.dut.m0_rlast_o) rlast_ok = false;
      if (total_beats == 3 && !h.dut.m0_rlast_o) rlast_ok = false;
      bool done = (h.dut.m0_rlast_o != 0);
      total_beats++;
      h.tick();
      if (done) break;
      continue;
    }
    h.tick();
  }

  // Drain orphaned Beat 2 & Beat 3 from SLV0
  bool q_active = (h.dut.s0_rready_o != 0);
  for (int b = 2; b < 4; ++b) {
    h.dut.s0_rvalid_i = 1;
    h.dut.s0_rdata_i  = 0xDEAD0000ULL | uint64_t(b);
    h.dut.s0_rlast_i  = (b == 3) ? 1 : 0;
    h.dut.eval();
    if (!h.dut.s0_rready_o || h.dut.m0_rvalid_o) q_active = false;
    h.tick();
  }
  h.dut.s0_rvalid_i = 0;
  h.dut.s0_rlast_i  = 0;
  h.dut.eval();

  CHECK(total_beats == 4 && okay_beats == 2 && slverr_beats == 2 && rlast_ok && q_active,
        "1C: Mid-burst 4-beat read timeout returns 2 OKAY + 2 SLVERR (RLAST only on Beat 3) + drains orphan Beats 2..3");
}

// Test 1D: ARREADY-never-asserted read timeout -> exact 4 SLVERR beats, NO permanent quarantine!
static void test_rd_arstall_timeout() {
  HubHarness h;
  h.reset();

  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x40000800ULL;
  h.dut.m0_arlen_i   = 3;
  h.dut.m0_rready_i  = 1;
  h.dut.s0_arready_i = 0; // Slave NEVER asserts ARREADY!
  h.dut.eval();

  int beats = 0;
  bool ar_accepted = false;
  bool rlast_ok = true;
  bool resp_ok = true;
  for (int cyc = 0; cyc < 60; ++cyc) {
    h.dut.eval();
    if (h.dut.m0_arvalid_i && h.dut.m0_arready_o) {
      ar_accepted = true;
      h.tick();
      h.dut.m0_arvalid_i = 0;
      h.dut.eval();
      continue;
    }
    if (h.dut.m0_rvalid_o) {
      if (!ar_accepted) resp_ok = false; // AXI4: RVALID must not precede AR handshake!
      if (h.dut.m0_rresp_o != 2) resp_ok = false;
      if (beats < 3 && h.dut.m0_rlast_o) rlast_ok = false;
      if (beats == 3 && !h.dut.m0_rlast_o) rlast_ok = false;
      bool done = (h.dut.m0_rlast_o != 0);
      beats++;
      h.tick();
      if (done) break;
      continue;
    }
    h.tick();
  }

  // Because SLV0 never accepted AR, quarantine must NOT be set (s0_rready_o == 0 and immediate read works!)
  h.dut.s0_arready_i = 1;
  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x40000820ULL;
  h.dut.m0_arlen_i   = 0;
  h.dut.eval();
  bool next_ar_ok = false;
  for (int cyc = 0; cyc < 6; ++cyc) {
    if (h.dut.s0_arvalid_o && h.dut.s0_arready_i) next_ar_ok = true;
    bool hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
    h.tick();
    if (hs) h.dut.m0_arvalid_i = 0;
    if (next_ar_ok) break;
  }
  CHECK(ar_accepted && beats == 4 && rlast_ok && resp_ok && next_ar_ok,
        "1D: ARREADY-stall read timeout completes AR then 4 SLVERR beats without false slave quarantine");
}

// Test 2A + 2B: Write timeout + post-timeout BVALID quarantine (no hijack of Write #2)
static void test_wr_timeout_and_quarantine() {
  HubHarness h;
  h.reset();

  // M1 issues Write #1 to SLV0 (0x4000_1000). SLV0 accepts AW + W, then stalls BVALID!
  h.dut.m1_awvalid_i = 1;
  h.dut.m1_awaddr_i  = 0x40001000ULL;
  h.dut.m1_wvalid_i  = 1;
  h.dut.m1_wdata_i   = 0x1122334455667788ULL;
  h.dut.m1_wstrb_i   = 0xFF;
  h.dut.m1_wlast_i   = 1;
  h.dut.m1_bready_i  = 0; // Hold BREADY=0 initially to prove stability!
  h.dut.s0_awready_i = 1;
  h.dut.s0_wready_i  = 1;
  h.dut.eval();

  bool s0_aw_seen = false, s0_w_seen = false;
  for (int i = 0; i < 10; ++i) {
    if (h.dut.s0_awvalid_o && h.dut.s0_awready_i) s0_aw_seen = true;
    if (h.dut.s0_wvalid_o  && h.dut.s0_wready_i)  s0_w_seen  = true;
    bool aw_hs = (h.dut.m1_awvalid_i && h.dut.m1_awready_o);
    bool w_hs  = (h.dut.m1_wvalid_i  && h.dut.m1_wready_o);
    h.tick();
    if (aw_hs) h.dut.m1_awvalid_i = 0;
    if (w_hs)  h.dut.m1_wvalid_i  = 0;
    if (s0_aw_seen && s0_w_seen && !h.dut.m1_awvalid_i && !h.dut.m1_wvalid_i) break;
  }
  h.dut.s0_awready_i = 0;
  h.dut.s0_wready_i  = 0;
  h.dut.eval();
  CHECK(s0_aw_seen && s0_w_seen, "2A.1: M1 Write #1 AW+W accepted by SLV0 before BVALID hang");

  // Wait for timeout -> M1 must see BVALID=1, BRESP=SLVERR, stable across 3 cycles of BREADY=0!
  bool bvalid_seen = false;
  bool b_stable = true;
  uint8_t got_bresp = 0;
  int hold = 0;
  for (int cyc = 0; cyc < 60; ++cyc) {
    h.dut.eval();
    if (h.dut.m1_bvalid_o) {
      bvalid_seen = true;
      got_bresp = h.dut.m1_bresp_o;
      if (hold < 3) {
        hold++;
        h.tick();
        if (!h.dut.m1_bvalid_o || h.dut.m1_bresp_o != got_bresp) b_stable = false;
        continue;
      } else {
        h.dut.m1_bready_i = 1;
        h.dut.eval();
        h.tick();
        break;
      }
    }
    h.tick();
  }
  CHECK(bvalid_seen && (got_bresp == 2) && b_stable,
        "2A.2: Write timeout returns stable BVALID + BRESP=SLVERR across BREADY=0 backpressure");

  // Test 2B ([R2-A0-P2-01]): Permanently dead / quarantined write slave Txn #2 & #3 fast-terminate
  // with deterministic BRESP=SLVERR (ZERO hang, ZERO SLV0 AW leak!) while s0_bready_o=1 keeps sinking orphans!
  h.dut.m1_bready_i  = 1;
  h.dut.s0_awready_i = 1;
  h.dut.s0_wready_i  = 1;
  bool leaked_aw = false;
  bool q_bready  = true;
  bool q_wr2_ok  = false, q_wr3_ok = false;

  for (int txn = 0; txn < 2; ++txn) {
    h.dut.m1_awvalid_i = 1;
    h.dut.m1_awaddr_i  = (txn == 0) ? 0x40002000ULL : 0x40002080ULL;
    h.dut.m1_wvalid_i  = 1;
    h.dut.m1_wdata_i   = 0xAABBCCDDEEFF0011ULL + uint64_t(txn);
    h.dut.m1_wstrb_i   = 0xFF;
    h.dut.m1_wlast_i   = 1;
    h.dut.eval();
    bool got_b = false;
    for (int i = 0; i < 20; ++i) {
      h.dut.eval();
      if (h.dut.s0_awvalid_o) leaked_aw = true;
      if (!h.dut.s0_bready_o) q_bready  = false;
      bool aw_hs = (h.dut.m1_awvalid_i && h.dut.m1_awready_o);
      bool w_hs  = (h.dut.m1_wvalid_i  && h.dut.m1_wready_o);
      bool b_hs  = (h.dut.m1_bvalid_o  && h.dut.m1_bready_i);
      if (b_hs) got_b = (h.dut.m1_bresp_o == 2); // AXI_RESP_SLVERR
      h.tick();
      if (aw_hs) h.dut.m1_awvalid_i = 0;
      if (w_hs)  h.dut.m1_wvalid_i  = 0;
      if (b_hs)  break;
    }
    h.dut.m1_awvalid_i = 0;
    h.dut.m1_wvalid_i  = 0;
    if (txn == 0) q_wr2_ok = got_b;
    else          q_wr3_ok = got_b;
  }

  CHECK(q_wr2_ok && q_wr3_ok && !leaked_aw && q_bready,
        "2B.1: Quarantined dead-slave Write Txn #2 & #3 fast-terminate SLVERR w/ ZERO hang & ZERO SLV0 AW leak");

  // Now SLV0 emits orphaned BVALID (BRESP=DECERR=3 to make any hijack unmistakable!)
  bool leaked_b = false;
  h.dut.s0_bvalid_i = 1;
  h.dut.s0_bresp_i  = 3;
  h.dut.s0_bid_i    = 1;
  h.dut.eval();
  if (h.dut.s0_awvalid_o) leaked_aw = true;
  if (h.dut.m1_bvalid_o)  leaked_b  = true;
  if (!h.dut.s0_bready_o) q_bready  = false;
  h.tick();
  h.dut.s0_bvalid_i = 0;
  h.dut.s0_bresp_i  = 0;
  h.dut.eval();

  CHECK(!leaked_aw && !leaked_b && q_bready,
        "2B.2: Write quarantine sinks orphaned BVALID without master hijack and clears cleanly");

  // Quarantine cleared -> fresh post-recovery Write #4 reaches SLV0 and gets its own fresh BRESP=OKAY!
  h.dut.m1_awvalid_i = 1;
  h.dut.m1_awaddr_i  = 0x40002000ULL;
  h.dut.m1_wvalid_i  = 1;
  h.dut.m1_wdata_i   = 0xAABBCCDDEEFF0011ULL;
  h.dut.m1_wstrb_i   = 0xFF;
  h.dut.m1_wlast_i   = 1;
  h.dut.m1_bready_i  = 1;
  h.dut.s0_awready_i = 1;
  h.dut.s0_wready_i  = 1;
  h.dut.eval();
  bool w2_aw = false, w2_w = false;
  uint32_t w2_addr = 0;
  for (int i = 0; i < 10; ++i) {
    if (h.dut.s0_awvalid_o && h.dut.s0_awready_i) { w2_aw = true; w2_addr = h.dut.s0_awaddr_o; }
    if (h.dut.s0_wvalid_o  && h.dut.s0_wready_i)  { w2_w  = true; }
    bool aw_hs = (h.dut.m1_awvalid_i && h.dut.m1_awready_o);
    bool w_hs  = (h.dut.m1_wvalid_i  && h.dut.m1_wready_o);
    h.tick();
    if (aw_hs) h.dut.m1_awvalid_i = 0;
    if (w_hs)  h.dut.m1_wvalid_i  = 0;
    if (w2_aw && w2_w) break;
  }
  h.dut.s0_awready_i = 0;
  h.dut.s0_wready_i  = 0;
  h.dut.s0_bvalid_i  = 1;
  h.dut.s0_bresp_i   = 0; // Fresh OKAY
  h.dut.s0_bid_i     = 1;
  h.dut.eval();

  bool w2_b_ok = false;
  for (int i = 0; i < 8; ++i) {
    if (h.dut.s0_bvalid_i && h.dut.s0_bready_o) {
      h.tick();
      h.dut.s0_bvalid_i = 0;
      h.dut.eval();
    } else {
      h.tick();
    }
    if (h.dut.m1_bvalid_o) {
      if (h.dut.m1_bresp_o == 0) w2_b_ok = true;
      h.tick();
      break;
    }
  }
  CHECK(w2_aw && w2_w && (w2_addr == 0x00002000U) && w2_b_ok,
        "2B.3: Post-quarantine Write delivered cleanly and gets its own fresh BRESP=OKAY");
}

// Test 2C: Split AW-accepted / W-stalled write timeout -> quarantine emits zero-strobe WLAST & drains BVALID!
static void test_wr_split_aw_timeout() {
  HubHarness h;
  h.reset();

  // Target SLV1 (no slave reg-slice, direct AW/W handshake!)
  h.dut.m1_awvalid_i = 1;
  h.dut.m1_awaddr_i  = 0x20000000ULL;
  h.dut.m1_wvalid_i  = 1;
  h.dut.m1_wdata_i   = 0xFEEDFACECAFEBABEULL;
  h.dut.m1_wstrb_i   = 0xFF;
  h.dut.m1_wlast_i   = 1;
  h.dut.m1_bready_i  = 1;
  h.dut.s1_awready_i = 1; // SLV1 accepts AW
  h.dut.s1_wready_i  = 0; // SLV1 stalls W!
  h.dut.eval();

  bool s1_aw_seen = false;
  for (int i = 0; i < 8; ++i) {
    if (h.dut.s1_awvalid_o && h.dut.s1_awready_i) s1_aw_seen = true;
    bool aw_hs = (h.dut.m1_awvalid_i && h.dut.m1_awready_o);
    bool w_hs  = (h.dut.m1_wvalid_i  && h.dut.m1_wready_o);
    h.tick();
    if (aw_hs) h.dut.m1_awvalid_i = 0;
    if (w_hs)  h.dut.m1_wvalid_i  = 0;
    if (s1_aw_seen) break;
  }
  h.dut.s1_awready_i = 0;

  // Wait for timeout -> M1 gets W drained & SLVERR; SLV1 quarantine must drive s1_wvalid_o=1 with dummy W!
  bool m1_slverr = false;
  bool q_w_seen = false;
  for (int cyc = 0; cyc < 60; ++cyc) {
    h.dut.eval();
    bool w_hs = (h.dut.m1_wvalid_i && h.dut.m1_wready_o);
    if (h.dut.m1_bvalid_o && h.dut.m1_bresp_o == 2) m1_slverr = true;
    if (m1_slverr && h.dut.s1_wvalid_o && h.dut.s1_bready_o) {
      q_w_seen = true;
      h.dut.s1_wready_i = 1;
      h.dut.eval();
      h.tick();
      h.dut.s1_wready_i = 0;
      break;
    }
    h.tick();
    if (w_hs) h.dut.m1_wvalid_i = 0;
  }
  // Slave emits orphaned BVALID after accepting quarantine's zero-strobe W -> clears quarantine!
  h.dut.s1_bvalid_i = 1;
  h.dut.s1_bresp_i  = 0;
  h.dut.eval();
  bool q_b_sunk = (h.dut.s1_bready_o != 0) && !h.dut.m1_bvalid_o;
  h.tick();
  h.dut.s1_bvalid_i = 0;
  h.dut.eval();

  CHECK(s1_aw_seen && m1_slverr && q_w_seen && q_b_sunk && !h.dut.s1_bready_o,
        "2C: Split AW-before-W timeout emits quarantine dummy W, sinks orphan BVALID, and clears quarantine");
}

// Test 3A + 3B + 3C: SLV2 (BootROM WB bridge) multi-beat error (Beat 0 & Beat 1) + ERR_SLAVE / MMIO burst
static void test_s2_and_err_multibeat_rlast() {
  HubHarness h;
  h.reset();

  // --- 3A: SLV2 4-beat (ARLEN=3) read faulting on Beat 0, with RREADY=0 backpressure ---
  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x80000000ULL;
  h.dut.m0_arlen_i   = 3;
  h.dut.m0_rready_i  = 1;
  h.dut.eval();

  bool wb_stb0 = false;
  for (int i = 0; i < 6; ++i) {
    bool ar_hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
    if (h.dut.bram_wb_stb_o) wb_stb0 = true;
    h.tick();
    if (ar_hs) { h.dut.m0_arvalid_i = 0; break; }
  }

  // Pulse bram_wb_err_i for 1 cycle while m0_rready_i == 0 (backpressure on Beat 0 error!)
  h.dut.bram_wb_err_i = 1;
  h.dut.m0_rready_i   = 0;
  h.dut.eval();
  bool b0_vld_during_bp = (h.dut.m0_rvalid_o == 1 && h.dut.m0_rresp_o == 2 && h.dut.m0_rlast_o == 0);
  h.tick();
  h.dut.bram_wb_err_i = 0; // 1-cycle WB error pulse ends!

  int beats_3a = 0;
  bool rlast_ok_3a = true;
  bool resp_ok_3a = true;
  bool extra_stb_3a = false;
  int bp_cnt = 0;

  for (int cyc = 0; cyc < 20; ++cyc) {
    bool bp = ((beats_3a == 2) && (bp_cnt < 2));
    h.dut.m0_rready_i = bp ? 0 : 1;
    h.dut.eval();
    if (h.dut.bram_wb_stb_o) extra_stb_3a = true;
    if (h.dut.m0_rvalid_o) {
      if (bp) {
        bp_cnt++;
        if (h.dut.m0_rresp_o != 2 || h.dut.m0_rlast_o != 0) resp_ok_3a = false;
        h.tick();
        continue;
      }
      if (h.dut.m0_rresp_o != 2) resp_ok_3a = false;
      if (beats_3a < 3 && h.dut.m0_rlast_o) rlast_ok_3a = false;
      if (beats_3a == 3 && !h.dut.m0_rlast_o) rlast_ok_3a = false;
      bool done = (h.dut.m0_rlast_o != 0);
      beats_3a++;
      h.tick();
      if (done) break;
      continue;
    }
    h.tick();
  }
  CHECK(wb_stb0 && b0_vld_during_bp && beats_3a == 4 && rlast_ok_3a && resp_ok_3a && !extra_stb_3a,
        "3A: SLV2 ARLEN=3 Beat-0 WB error emits exact 4 SLVERR beats, RLAST ONLY on Beat 3, zero extra WB strobes");

  // --- 3B: SLV2 4-beat read: Beat 0 OKAY (0x1234), Beat 1 ERR -> 1 OKAY + 3 SLVERR, RLAST only on Beat 3 ---
  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x80000100ULL;
  h.dut.m0_arlen_i   = 3;
  h.dut.m0_rready_i  = 1;
  h.dut.eval();
  for (int i = 0; i < 6; ++i) {
    bool ar_hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
    h.tick();
    if (ar_hs) { h.dut.m0_arvalid_i = 0; break; }
  }

  // Beat 0: OKAY
  h.dut.bram_wb_ack_i = 1;
  h.dut.bram_wb_dat_i = 0x123456789ABCDEF0ULL;
  h.dut.eval();
  bool b0_ok = (h.dut.m0_rvalid_o == 1 && h.dut.m0_rresp_o == 0 &&
                h.dut.m0_rlast_o == 0 && h.dut.m0_rdata_o == 0x123456789ABCDEF0ULL &&
                h.dut.bram_wb_stb_o == 1 && h.dut.bram_wb_adr_o == 0x80000108U);
  h.tick();
  h.dut.bram_wb_ack_i = 0;

  // Beat 1: ERR
  h.dut.bram_wb_err_i = 1;
  h.dut.eval();
  bool b1_ok = (h.dut.m0_rvalid_o == 1 && h.dut.m0_rresp_o == 2 &&
                h.dut.m0_rlast_o == 0 && h.dut.bram_wb_stb_o == 0);
  h.tick();
  h.dut.bram_wb_err_i = 0;

  // Beat 2 & Beat 3: drained by s2_err_q
  h.dut.eval();
  bool b2_ok = (h.dut.m0_rvalid_o == 1 && h.dut.m0_rresp_o == 2 &&
                h.dut.m0_rlast_o == 0 && h.dut.bram_wb_stb_o == 0);
  h.tick();
  h.dut.eval();
  bool b3_ok = (h.dut.m0_rvalid_o == 1 && h.dut.m0_rresp_o == 2 &&
                h.dut.m0_rlast_o == 1 && h.dut.bram_wb_stb_o == 0);
  h.tick();
  h.dut.eval();
  bool idle_after = (h.dut.m0_rvalid_o == 0 && h.dut.bram_wb_cyc_o == 0);

  CHECK(b0_ok && b1_ok && b2_ok && b3_ok && idle_after,
        "3B: SLV2 ARLEN=3 Beat-0 OKAY + Beat-1 WB error emits exact 4 beats (1 OKAY + 3 SLVERR, RLAST only on Beat 3)");

  // --- 3C: Illegal multi-beat read to MMIO (0x1000_0000, ARLEN=3) -> ERR_SLAVE exact 4 DECERR beats ---
  h.dut.m0_arvalid_i = 1;
  h.dut.m0_araddr_i  = 0x10000000ULL;
  h.dut.m0_arlen_i   = 3;
  h.dut.m0_rready_i  = 1;
  h.dut.eval();

  int beats_3c = 0;
  bool rlast_ok_3c = true;
  bool resp_ok_3c = true;
  bool mmio_fired = false;
  for (int cyc = 0; cyc < 20; ++cyc) {
    h.dut.eval();
    if (h.dut.mmio_req_active_o) mmio_fired = true;
    bool ar_hs = (h.dut.m0_arvalid_i && h.dut.m0_arready_o);
    if (h.dut.m0_rvalid_o) {
      if (h.dut.m0_rresp_o != 3) resp_ok_3c = false; // DECERR = 2'b11
      if (beats_3c < 3 && h.dut.m0_rlast_o) rlast_ok_3c = false;
      if (beats_3c == 3 && !h.dut.m0_rlast_o) rlast_ok_3c = false;
      bool done = (h.dut.m0_rlast_o != 0);
      beats_3c++;
      h.tick();
      if (ar_hs) h.dut.m0_arvalid_i = 0;
      if (done) break;
      continue;
    }
    h.tick();
    if (ar_hs) h.dut.m0_arvalid_i = 0;
  }
  CHECK(!mmio_fired && beats_3c == 4 && rlast_ok_3c && resp_ok_3c,
        "3C: Multi-beat MMIO burst routed to ERR_SLAVE emitting exact 4 DECERR beats with RLAST ONLY on Beat 3");
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== [A0-P2-01] Directed AXI4 SmartHub RLAST & Quarantine Suite ===\n");
  test_rd_timeout_and_quarantine();
  test_rd_midburst_timeout();
  test_rd_arstall_timeout();
  test_wr_timeout_and_quarantine();
  test_wr_split_aw_timeout();
  test_s2_and_err_multibeat_rlast();
  std::printf("SMARTHUB SUMMARY: %d PASS, %d FAIL\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}

#elif defined(TEST_DDR3_CDC)
#include "Vtang_ddr3_subsys.h"

struct DdrCdcHarness {
  Vtang_ddr3_subsys dut;
  uint64_t t_ps = 0;
  uint64_t next_soc_ps = 16800; // 29.762 MHz
  uint64_t next_ddr_ps = 6400;  // 78.125 MHz

  DdrCdcHarness() {
    dut.clk_i            = 0;
    dut.rst_i            = 1;
    dut.ddr_ref_clk_i    = 0;
    dut.ddr_mem_clk_i    = 0;
    dut.ddr_pll_lock_i   = 0;
    dut.mem_req_valid_i  = 0;
    dut.mem_req_we_i     = 0;
    dut.mem_req_addr32_i = 0;
    for (int i = 0; i < 8; ++i) dut.mem_req_wdata_i[i] = 0;
    dut.mem_req_wstrb_i  = 0;
    dut.ddr_lat_cyc_i    = 0;
    dut.is_dma_i         = 0;
    dut.eval();
  }

  void step_soc_cycle() {
    bool rose = false, fell = false;
    while (!(rose && fell)) {
      if (next_ddr_ps <= next_soc_ps) {
        t_ps = next_ddr_ps;
        next_ddr_ps += 6400;
        dut.ddr_mem_clk_i ^= 1;
        dut.ddr_ref_clk_i = dut.ddr_mem_clk_i;
        dut.eval();
      } else {
        t_ps = next_soc_ps;
        next_soc_ps += 16800;
        dut.clk_i ^= 1;
        dut.eval();
        if (dut.clk_i) rose = true;
        else if (rose) fell = true;
      }
    }
  }

  void step_ddr_cycle() {
    bool rose = false, fell = false;
    while (!(rose && fell)) {
      if (next_ddr_ps <= next_soc_ps) {
        t_ps = next_ddr_ps;
        next_ddr_ps += 6400;
        dut.ddr_mem_clk_i ^= 1;
        dut.ddr_ref_clk_i = dut.ddr_mem_clk_i;
        dut.eval();
        if (dut.ddr_mem_clk_i) rose = true;
        else if (rose) fell = true;
      } else {
        t_ps = next_soc_ps;
        next_soc_ps += 16800;
        dut.clk_i ^= 1;
        dut.eval();
      }
    }
  }

  bool do_write(uint32_t addr32, const std::array<uint32_t, 8>& data, uint32_t wstrb = 0xFFFFFFFFU) {
    dut.mem_req_valid_i  = 1;
    dut.mem_req_we_i     = 1;
    dut.mem_req_addr32_i = addr32;
    for (int i = 0; i < 8; ++i) dut.mem_req_wdata_i[i] = data[i];
    dut.mem_req_wstrb_i  = wstrb;
    int guard = 0;
    while (!dut.mem_req_ready_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    step_soc_cycle();
    dut.mem_req_valid_i = 0;
    guard = 0;
    while (!dut.mem_rsp_valid_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    step_soc_cycle(); // Consume 1-cycle mem_rsp_valid_o pulse
    return true;
  }

  bool do_read(uint32_t addr32, std::array<uint32_t, 8>& out) {
    dut.mem_req_valid_i  = 1;
    dut.mem_req_we_i     = 0;
    dut.mem_req_addr32_i = addr32;
    dut.mem_req_wstrb_i  = 0;
    int guard = 0;
    while (!dut.mem_req_ready_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    step_soc_cycle();
    dut.mem_req_valid_i = 0;
    guard = 0;
    while (!dut.mem_rsp_valid_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    for (int i = 0; i < 8; ++i) out[i] = dut.mem_rsp_rdata_o[i];
    step_soc_cycle(); // Consume 1-cycle mem_rsp_valid_o pulse
    return true;
  }

  // Launch a request and return immediately AFTER it is accepted (cdc_busy_q == 1, in-flight!)
  bool launch_inflight(uint32_t addr32, bool we, const std::array<uint32_t, 8>& data) {
    dut.mem_req_valid_i  = 1;
    dut.mem_req_we_i     = we ? 1 : 0;
    dut.mem_req_addr32_i = addr32;
    for (int i = 0; i < 8; ++i) dut.mem_req_wdata_i[i] = data[i];
    dut.mem_req_wstrb_i  = we ? 0xFFFFFFFFU : 0;
    int guard = 0;
    while (!dut.mem_req_ready_o && guard++ < 500) step_soc_cycle();
    if (guard >= 500) return false;
    step_soc_cycle();
    dut.mem_req_valid_i = 0;
    return true;
  }
};

static std::array<uint32_t, 8> make_pat(uint32_t seed) {
  std::array<uint32_t, 8> v{};
  for (int i = 0; i < 8; ++i) v[i] = seed ^ (0x01010101U * uint32_t(i + 1));
  return v;
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* tag = (argc > 1) ? argv[1] : "default";
  std::printf("=== [A0-P2-01] Directed DDR3 CDC Reset & X-Immunity Suite (%s) ===\n", tag);

  DdrCdcHarness h;
  CHECK(h.dut.ddr_is_real_emif_o == 1, "4A.0: Compiled with -DGOWIN_DDR3_EMIF");

  // 4A: Power-on bringup (tests both --x-initial 0 and --x-initial 1!)
  for (int i = 0; i < 8; ++i) h.step_soc_cycle();
  h.dut.ddr_pll_lock_i = 1;
  h.dut.rst_i = 0;

  int cal_wait = 0;
  bool spurious_rsp_por = false;
  while ((!h.dut.ddr_calib_done_o || !h.dut.mem_req_ready_o) && cal_wait++ < 500) {
    if (h.dut.mem_rsp_valid_o) spurious_rsp_por = true;
    h.step_soc_cycle();
  }
  CHECK(h.dut.ddr_calib_done_o && h.dut.mem_req_ready_o && !spurious_rsp_por && cal_wait < 500,
        "4A.1: POR joint CDC reset completes cleanly with zero spurious rsp (zero X-lockup)");

  // Seed 8 distinct blocks so stale-data hijacks are immediately obvious
  std::array<std::array<uint32_t, 8>, 8> pats;
  bool init_ok = true;
  for (uint32_t i = 0; i < 8; ++i) {
    pats[i] = make_pat(0xA0000000U | (i << 16) | 0x1357U);
    if (!h.do_write(16 + i, pats[i])) init_ok = false;
  }
  for (uint32_t i = 0; i < 8; ++i) {
    std::array<uint32_t, 8> r{};
    if (!h.do_read(16 + i, r) || r != pats[i]) init_ok = false;
  }
  CHECK(init_ok, "4A.2: Initial 8x 256-bit write/readback bit-exact across async clocks");

  // 4B: Mid-flight soft-reset (`rst_i` while `cdc_busy_q == 1`) across delays 0..3 & pulse widths 1, 4, 12!
  int mid_rst_fail = 0;
  int spurious_after_rst = 0;
  int ready_leaked_during_rst = 0;
  const int pulse_widths[3] = {1, 4, 12};

  for (int iter = 0; iter < 12; ++iter) {
    uint32_t victim_idx = uint32_t(iter % 4);
    uint32_t fresh_idx  = uint32_t(4 + (iter % 4));
    bool do_wr_inflight = ((iter & 1) != 0);
    int delay_before_rst = iter % 3; // 0, 1, 2 SoC cycles after launch!
    int pw = pulse_widths[iter % 3];

    // Alternate starting toggle polarity by injecting an optional extra read on odd rounds
    if ((iter % 5) == 0) {
      std::array<uint32_t, 8> dummy{};
      if (!h.do_read(16 + victim_idx, dummy) || dummy != pats[victim_idx]) mid_rst_fail++;
    }

    // Launch in-flight op (READ to victim_idx, or WRITE to scratch addr 40 so pats[] stay intact!)
    auto scratch_pat = make_pat(0xDEAD0000U + uint32_t(iter));
    if (!h.launch_inflight(do_wr_inflight ? 40U : (16U + victim_idx), do_wr_inflight, scratch_pat)) {
      mid_rst_fail++;
      break;
    }
    for (int d = 0; d < delay_before_rst; ++d) h.step_soc_cycle();

    // Assert soft-reset MID-FLIGHT!
    h.dut.rst_i = 1;
    for (int p = 0; p < pw; ++p) {
      h.step_soc_cycle();
      if (h.dut.mem_req_ready_o) ready_leaked_during_rst++;
    }
    h.dut.rst_i = 0;

    // Wait for joint reset handshake to complete (mem_req_ready_o must stay 0 until DDR drains & resets!)
    int w = 0;
    while (!h.dut.mem_req_ready_o && w++ < 200) {
      if (h.dut.mem_rsp_valid_o) spurious_after_rst++;
      h.step_soc_cycle();
    }
    if (w >= 200) { mid_rst_fail++; break; }

    // Immediately read fresh_idx: MUST return exact pats[fresh_idx], NEVER stale pats[victim_idx] or 0!
    std::array<uint32_t, 8> r{};
    if (!h.do_read(16 + fresh_idx, r) || r != pats[fresh_idx]) {
      std::fprintf(stderr, "    [iter %d] stale/wrong data after mid-flight rst! got=%08x exp=%08x\n",
                   iter, r[0], pats[fresh_idx][0]);
      mid_rst_fail++;
    }
  }
  CHECK(mid_rst_fail == 0 && spurious_after_rst == 0 && ready_leaked_during_rst == 0,
        "4B: 12x mid-flight soft-reset (1/4/12c pulses, R+W, odd/even tog) -> zero stale rdata hijack, zero spurious rsp");

  // 4C: `ddr_ui_rst` recalibration (`ddr_pll_lock_i` 1->0->1) while `rst_i == 0`!
  // Test BOTH idle with cdc_req_tog_q==1 (odd txns) AND mid-flight while cdc_busy_q==1!
  int recal_fail = 0;
  int recal_spurious = 0;
  const int ddr_rst_lens[4] = {1, 2, 6, 20};

  for (int tc = 0; tc < 8; ++tc) {
    bool inflight = (tc >= 4);
    int rlen = ddr_rst_lens[tc & 3];

    // Write canary block 50, then perform 1 write (or 2) to exercise both odd & even toggles
    auto canary = make_pat(0x55550000U + uint32_t(tc));
    if (!h.do_write(50, canary)) { recal_fail++; break; }
    if ((tc & 1) != 0) {
      // Extra write to addr 51 to flip toggle polarity!
      auto p51 = make_pat(0x66660000U + uint32_t(tc));
      if (!h.do_write(51, p51)) { recal_fail++; break; }
    }

    if (inflight) {
      // Launch an in-flight read to addr 16, then drop PLL lock across delays 0..3!
      if (!h.launch_inflight(16, false, canary)) { recal_fail++; break; }
      for (int d = 0; d < (tc & 3); ++d) h.step_soc_cycle();
    }

    // Trigger DDR3 EMIF recalibration (`ddr_ui_rst = 1`) while `rst_i == 0`!
    h.dut.ddr_pll_lock_i = 0;
    for (int d = 0; d < rlen; ++d) h.step_ddr_cycle();
    h.dut.ddr_pll_lock_i = 1;

    // Wait for recalibration + joint CDC re-sync!
    // [R2-A0-P2-01]:
    //   - When `inflight == false`: ZERO `mem_rsp_valid_o` across entire recalibration & idle window!
    //   - When `inflight == true`: `replay_req_q` transparently replays the interrupted READ to addr 16
    //     post-recalibration and delivers EXACTLY ONE `mem_rsp_valid_o` with exact `pats[0]` data!
    int wait = 0;
    int rsp_cnt = 0;
    std::array<uint32_t, 8> replay_rdata{};
    for (int s = 0; s < 8; ++s) {
      if (h.dut.mem_rsp_valid_o) {
        rsp_cnt++;
        for (int k = 0; k < 8; ++k) replay_rdata[k] = h.dut.mem_rsp_rdata_o[k];
      }
      h.step_soc_cycle();
    }
    while ((!h.dut.ddr_calib_done_o || !h.dut.mem_req_ready_o) && wait++ < 500) {
      if (h.dut.mem_rsp_valid_o) {
        rsp_cnt++;
        for (int k = 0; k < 8; ++k) replay_rdata[k] = h.dut.mem_rsp_rdata_o[k];
      }
      h.step_soc_cycle();
    }
    if (wait >= 500) {
      std::fprintf(stderr, "    [recal tc %d] timeout waiting for ready\n", tc);
      recal_fail++;
      break;
    }
    // `cdc_busy_q <= 0` and `rsp_valid_q <= 1` assert on the same cycle! Sample the exit cycle before idle check.
    if (h.dut.mem_rsp_valid_o) {
      rsp_cnt++;
      for (int k = 0; k < 8; ++k) replay_rdata[k] = h.dut.mem_rsp_rdata_o[k];
    }
    h.step_soc_cycle();

    // Stay idle 16 cycles -> verify ZERO extra/phantom responses
    for (int s = 0; s < 16; ++s) {
      if (h.dut.mem_rsp_valid_o) {
        rsp_cnt++;
        recal_spurious++;
      }
      h.step_soc_cycle();
    }

    if (!inflight) {
      if (rsp_cnt != 0) {
        std::fprintf(stderr, "    [recal tc %d idle] unexpected rsp_cnt=%d\n", tc, rsp_cnt);
        recal_spurious++;
      }
    } else {
      if (rsp_cnt != 1 || replay_rdata != pats[0]) {
        std::fprintf(stderr, "    [recal tc %d inflight] replay mismatch! rsp_cnt=%d got=%08x exp=%08x\n",
                     tc, rsp_cnt, replay_rdata[0], pats[0][0]);
        recal_fail++;
      }
    }

    // Verify all seeded blocks + canary are 100% intact & CDC toggle is cleanly in sync!
    std::array<uint32_t, 8> r_can{}, r_p0{};
    if (!h.do_read(50, r_can) || r_can != canary) {
      std::fprintf(stderr, "    [recal tc %d] canary mismatch! got=%08x exp=%08x\n", tc, r_can[0], canary[0]);
      recal_fail++;
    }
    if (!h.do_read(16, r_p0) || r_p0 != pats[0]) {
      std::fprintf(stderr, "    [recal tc %d] pats[0] mismatch! got=%08x exp=%08x\n", tc, r_p0[0], pats[0][0]);
      recal_fail++;
    }
  }
  CHECK(recal_fail == 0 && recal_spurious == 0,
        "4C: 8x ddr_ui_rst recalibration (idle=0 rsp, mid-flight READ replays exact 1x pats[0] post-recal!)");

  // 4E ([R2-A0-P2-01]): Mid-flight WRITE interrupted by `ddr_ui_rst` (`rst_i == 0`) replays & commits exact data!
  {
    auto wr_pat = make_pat(0xBEEFCAFEU);
    bool launched = h.launch_inflight(55, true, wr_pat);
    h.step_soc_cycle();
    h.dut.ddr_pll_lock_i = 0;
    for (int d = 0; d < 6; ++d) h.step_ddr_cycle();
    h.dut.ddr_pll_lock_i = 1;
    int wr_rsp_cnt = 0;
    for (int s = 0; s < 8; ++s) {
      if (h.dut.mem_rsp_valid_o) wr_rsp_cnt++;
      h.step_soc_cycle();
    }
    int w = 0;
    while ((!h.dut.ddr_calib_done_o || !h.dut.mem_req_ready_o) && w++ < 500) {
      if (h.dut.mem_rsp_valid_o) wr_rsp_cnt++;
      h.step_soc_cycle();
    }
    if (h.dut.mem_rsp_valid_o) wr_rsp_cnt++;
    h.step_soc_cycle();
    std::array<uint32_t, 8> rb{};
    bool rb_ok = launched && (w < 500) && (wr_rsp_cnt == 1) && h.do_read(55, rb) && (rb == wr_pat);
    CHECK(rb_ok,
          "4E: Mid-flight WRITE during ddr_ui_rst (rst_i==0) replays 1x post-recal and commits exact 256b data");
  }

  // 4D: Reverse POR release order (`rst_i` drops BEFORE `ddr_pll_lock_i` rises!)
  {
    DdrCdcHarness h2;
    for (int i = 0; i < 6; ++i) h2.step_soc_cycle();
    h2.dut.rst_i = 0; // Release SoC reset while DDR PLL is STILL unlocked (ddr_ui_rst==1)!
    bool early_ready = false;
    for (int i = 0; i < 20; ++i) {
      if (h2.dut.mem_req_ready_o) early_ready = true;
      h2.step_soc_cycle();
    }
    h2.dut.ddr_pll_lock_i = 1; // Now release DDR reset!
    int w = 0;
    while ((!h2.dut.ddr_calib_done_o || !h2.dut.mem_req_ready_o) && w++ < 500) h2.step_soc_cycle();
    auto p = make_pat(0xCAFEBABEU);
    std::array<uint32_t, 8> r{};
    bool rw_ok = (w < 500) && h2.do_write(7, p) && h2.do_read(7, r) && (r == p);
    CHECK(!early_ready && rw_ok,
          "4D: Reverse reset release order (rst_i=0 before ddr_pll_lock_i=1) holds ready=0 then passes RW");
  }

  std::printf("DDR3 CDC SUMMARY (%s): %d PASS, %d FAIL\n", tag, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}

#else
#error "Must define either TEST_SMARTHUB or TEST_DDR3_CDC"
#endif
