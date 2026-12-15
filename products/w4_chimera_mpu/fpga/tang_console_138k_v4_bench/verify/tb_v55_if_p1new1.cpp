// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_v55_if_p1new1.cpp -- Directed Verilator Unit Regression for [P1-NEW-1]
// (`mcu_if_stage`: `ibuf_inval_i` in `IBUF_RD0` while `ic_fill_active_q == 1`)
//
// Verifies BOTH FPGA (`rtl/mcu_core/mcu_if_stage.sv`) and 55nm ASIC override
// (`pnr/icsprout55_v5_asic/rtl_asic_overrides/mcu_if_stage.sv`, ASIC_PIPE_OPT=1):
//   1A: Deadlock regression (`ic_fill_active_q=1, ic_ar_sent_q=0, imem_arready_i=1,
//       ibuf_st_q=IBUF_RD0, ibuf_inval_i=1`) -> must NOT latch `ibuf_ar_sent_q=1`
//       from `ic_fill`'s AR handshake or deadlock in `IBUF_ABORT_DRAIN`.
//   1B: Spurious post-trap IO read regression (`ic_fill_active_q=1, ic_ar_sent_q=1,
//       ibuf_st_q=IBUF_RD0(IO PA), ibuf_inval_i=1`) -> must return to `IBUF_IDLE`
//       immediately and issue ZERO post-trap AXI4 read to the dead IO address.
//   1C: Spurious post-trap IO read regression (`ic_fill_active_q=1, ic_ar_sent_q=0,
//       imem_arready_i=0, ibuf_st_q=IBUF_RD0(IO PA), ibuf_inval_i=1`) -> must keep
//       `ic_fill` AR channel stable and issue ZERO post-trap IO read.
//   1D: AXI4 AR-stability control (`ic_fill_active_q=0, ibuf_st_q=IBUF_RD0,
//       imem_arready_i=0, ibuf_inval_i=1`) -> must hold `ARVALID`/`ARADDR`/`ARLEN`
//       stable until `ARREADY=1` and drain 1 R beat cleanly via `IBUF_ABORT_DRAIN`.
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "verilated.h"
#include "Vmcu_if_stage.h"

static int g_pass = 0;
static int g_fail = 0;

static void check(bool cond, const char* msg) {
  if (cond) {
    ++g_pass;
    std::printf("  [PASS] %s\n", msg);
  } else {
    ++g_fail;
    std::printf("  [FAIL] %s\n", msg);
  }
}

struct IfHarness {
  Vmcu_if_stage dut;
  bool     proto_ok       = true;
  bool     prev_arvalid   = false;
  bool     prev_arready   = false;
  uint64_t prev_araddr    = 0;
  uint8_t  prev_arlen     = 0;
  uint64_t cyc            = 0;

  IfHarness() {
    clear_inputs();
    reset();
  }

  void clear_inputs() {
    dut.clk_i               = 0;
    dut.rst_i               = 0;
    dut.bram_if_dat_i       = 0x0000001300000013ULL;
    dut.ic_flush_i          = 0;
    dut.in_npipe_i          = 0;
    dut.np_enter_i          = 0;
    dut.enter_pc_i          = 0x80000000ULL;
    dut.np_stall_id_i       = 0;
    dut.np_ex_redir_i       = 0;
    dut.np_ex_redir_tgt_i   = 0x80000000ULL;
    dut.mstatus_fs_on_i     = 0;
    dut.frm_legal_i         = 1;
    std::memset(&dut.bpu_pred_i, 0, sizeof(dut.bpu_pred_i));
    dut.lookup_pc_i         = 0;
    dut.ibuf_inval_i        = 0;
    dut.ibuf_refill_start_i = 0;
    dut.ibuf_hi_oob_i       = 0;
    dut.ibuf_for_guest_i    = 0;
    dut.ibuf_refill_pc_i    = 0;
    dut.mmu_if_en_i         = 0;
    dut.pmp_if_en_i         = 0;
    dut.immu_hit_i          = 1;
    dut.immu_pa_i           = 0;
    dut.immu_pbmt_i         = 0;
    dut.immu_pmp_ok_i       = 1;
    dut.immu_pmp_uni_i      = 1;
    dut.immu_rsp_valid_i    = 0;
    dut.immu_rsp_pa_i       = 0;
    dut.immu_rsp_pbmt_i     = 0;
    dut.immu_rsp_fault_i    = 0;
    dut.immu_rsp_cause_i    = 0;
    dut.immu_rsp_tval_i     = 0;
    dut.imem_arready_i      = 0;
    dut.imem_rvalid_i       = 0;
    dut.imem_rdata_i        = 0;
    dut.imem_rresp_i        = 0;
    dut.imem_rlast_i        = 0;
#ifdef IS_ASIC_BUILD
    dut.mbist_en_i          = 0;
    dut.mbist_we_i          = 0;
    dut.mbist_sel_i         = 0;
    dut.mbist_addr_i        = 0;
    dut.mbist_din_i         = 0;
#endif
  }

  void reset() {
    proto_ok     = true;
    prev_arvalid = false;
    prev_arready = false;
    prev_araddr  = 0;
    prev_arlen   = 0;
    cyc          = 0;
    dut.rst_i    = 1;
    for (int i = 0; i < 4; ++i) {
      dut.clk_i = 1; dut.eval();
      dut.clk_i = 0; dut.eval();
    }
    dut.rst_i = 0;
    dut.eval();
  }

  void tick() {
    dut.eval();
    if (cyc > 0 && prev_arvalid && !prev_arready) {
      if (!dut.imem_arvalid_o ||
          dut.imem_araddr_o != prev_araddr ||
          dut.imem_arlen_o  != prev_arlen) {
        proto_ok = false;
        std::printf("  [PROTO VIOLATION] cyc=%llu prev=(v=%d a=%08llx l=%u) cur=(v=%d a=%08llx l=%u)\n",
                    (unsigned long long)cyc, int(prev_arvalid),
                    (unsigned long long)prev_araddr, unsigned(prev_arlen),
                    int(dut.imem_arvalid_o), (unsigned long long)dut.imem_araddr_o,
                    unsigned(dut.imem_arlen_o));
      }
    }
    prev_arvalid = (dut.imem_arvalid_o != 0);
    prev_arready = (dut.imem_arready_i != 0);
    prev_araddr  = dut.imem_araddr_o;
    prev_arlen   = dut.imem_arlen_o;

    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cyc;
  }

  // Trigger a cold NPIPE L1I refill at `ic_line_pa` (leaves ic_fill_active_q=1, ic_ar_sent_q=0)
  void start_cold_npipe_ic_fill(uint64_t ic_line_pa) {
    clear_inputs();
    dut.np_enter_i     = 1;
    dut.enter_pc_i     = ic_line_pa;
    dut.in_npipe_i     = 0;
    dut.imem_arready_i = 0;
    tick();

    dut.np_enter_i     = 0;
    dut.in_npipe_i     = 1;
    dut.imem_arready_i = 0;
    tick();
  }

  // Drain 4 R beats for an accepted ic_fill burst while counting any unexpected AR assertions
  void drain_ic_fill_beats(int& extra_ar_cnt, uint64_t& last_extra_ar_addr) {
    for (int b = 0; b < 4; ++b) {
      dut.imem_rvalid_i = 1;
      dut.imem_rdata_i  = 0x0000001300000013ULL;
      dut.imem_rresp_i  = 0;
      dut.imem_rlast_i  = (b == 3) ? 1 : 0;
      dut.imem_arready_i = 1;
      dut.eval();
      if (dut.imem_arvalid_o) {
        extra_ar_cnt++;
        last_extra_ar_addr = dut.imem_araddr_o;
      }
      tick();
    }
    dut.imem_rvalid_i = 0;
    dut.imem_rlast_i  = 0;
    for (int i = 0; i < 16; ++i) {
      dut.imem_arready_i = 1;
      dut.eval();
      if (dut.imem_arvalid_o) {
        extra_ar_cnt++;
        last_extra_ar_addr = dut.imem_araddr_o;
      }
      tick();
    }
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* tag = (argc > 1) ? argv[1] : "IF_STAGE";
  std::printf("\n=== [P1-NEW-1] Direct mcu_if_stage Regression (%s) ===\n", tag);

  // ---- 1A: Deadlock trigger (ic_fill_active=1, ic_ar_sent=0, imem_arready=1 on ibuf_inval cycle) ----
  {
    IfHarness h;
    const uint64_t IC_PA = 0x40001000ULL;
    const uint64_t IO_PA = 0x10000040ULL;

    h.start_cold_npipe_ic_fill(IC_PA);
    h.dut.eval();
    bool ar_is_ic = (h.dut.imem_arvalid_o == 1) && (h.dut.imem_araddr_o == IC_PA) && (h.dut.imem_arlen_o == 3);

    // Exit NPIPE and enter IBUF_RD0 on IO_PA while ic_fill is active and !ic_ar_sent
    h.dut.in_npipe_i          = 0;
    h.dut.ibuf_refill_start_i = 1;
    h.dut.ibuf_refill_pc_i    = IO_PA;
    h.dut.imem_arready_i      = 0;
    h.tick();

    h.dut.ibuf_refill_start_i = 0;
    h.dut.eval();
    bool ibuf_busy_before = (h.dut.ibuf_refill_busy_o == 1);

    // Fire ibuf_inval_i on the EXACT cycle ic_fill's AR handshakes (imem_arready_i=1)!
    h.dut.ibuf_inval_i   = 1;
    h.dut.imem_arready_i = 1;
    h.tick();

    h.dut.ibuf_inval_i   = 0;
    h.dut.imem_arready_i = 0;
    h.dut.eval();
    bool ibuf_idle_immed = (h.dut.ibuf_refill_busy_o == 0);

    int extra_ar = 0;
    uint64_t extra_addr = 0;
    h.drain_ic_fill_beats(extra_ar, extra_addr);
    h.dut.eval();
    bool clean_after = (h.dut.ibuf_refill_busy_o == 0) && (h.dut.ic_fill_busy_o == 0);

    check(ar_is_ic && ibuf_busy_before && ibuf_idle_immed && clean_after && extra_ar == 0 && h.proto_ok,
          "P1-NEW-1A IBUF_RD0 + ibuf_inval on ic_fill ARREADY cycle: immediate IBUF_IDLE (0 deadlock, 0 spurious AR)");
  }

  // ---- 1B: Spurious post-trap IO read trigger (ic_fill_active=1, ic_ar_sent=1, ibuf_inval=1) ----
  {
    IfHarness h;
    const uint64_t IC_PA = 0x40002000ULL;
    const uint64_t IO_PA = 0x10000080ULL;

    h.start_cold_npipe_ic_fill(IC_PA);

    // Accept ic_fill AR on the same cycle we exit NPIPE and enter IBUF_RD0(IO_PA)
    h.dut.in_npipe_i          = 0;
    h.dut.ibuf_refill_start_i = 1;
    h.dut.ibuf_refill_pc_i    = IO_PA;
    h.dut.imem_arready_i      = 1;
    h.tick();

    // Now ic_fill_active=1, ic_ar_sent=1, ibuf_st=IBUF_RD0(IO_PA), ibuf_ar_sent=0
    h.dut.ibuf_refill_start_i = 0;
    h.dut.imem_arready_i      = 1;
    h.dut.eval();
    bool busy_before = (h.dut.ibuf_refill_busy_o == 1) && (h.dut.imem_arvalid_o == 0);

    h.dut.ibuf_inval_i = 1;
    h.tick();

    h.dut.ibuf_inval_i = 0;
    h.dut.eval();
    bool idle_immed = (h.dut.ibuf_refill_busy_o == 0);

    int extra_ar = 0;
    uint64_t extra_addr = 0;
    h.drain_ic_fill_beats(extra_ar, extra_addr);
    h.dut.eval();
    bool clean_after = (h.dut.ibuf_refill_busy_o == 0) && (h.dut.ic_fill_busy_o == 0);

    check(busy_before && idle_immed && clean_after && extra_ar == 0 && h.proto_ok,
          "P1-NEW-1B IBUF_RD0(IO) + ibuf_inval while ic_ar_sent=1: immediate IBUF_IDLE (0 spurious post-trap IO read)");
  }

  // ---- 1C: Spurious post-trap IO read trigger (ic_fill_active=1, ic_ar_sent=0, imem_arready=0, ibuf_inval=1) ----
  {
    IfHarness h;
    const uint64_t IC_PA = 0x40003000ULL;
    const uint64_t IO_PA = 0x100000C0ULL;

    h.start_cold_npipe_ic_fill(IC_PA);

    h.dut.in_npipe_i          = 0;
    h.dut.ibuf_refill_start_i = 1;
    h.dut.ibuf_refill_pc_i    = IO_PA;
    h.dut.imem_arready_i      = 0;
    h.tick();

    h.dut.ibuf_refill_start_i = 0;
    h.dut.ibuf_inval_i        = 1;
    h.dut.imem_arready_i      = 0;
    h.tick();

    h.dut.ibuf_inval_i = 0;
    h.dut.eval();
    bool idle_immed = (h.dut.ibuf_refill_busy_o == 0) &&
                      (h.dut.imem_arvalid_o == 1) && (h.dut.imem_araddr_o == IC_PA) && (h.dut.imem_arlen_o == 3);

    // Accept ic_fill AR on next cycle, then drain 4 R beats
    h.dut.imem_arready_i = 1;
    h.tick();

    int extra_ar = 0;
    uint64_t extra_addr = 0;
    h.drain_ic_fill_beats(extra_ar, extra_addr);
    h.dut.eval();
    bool clean_after = (h.dut.ibuf_refill_busy_o == 0) && (h.dut.ic_fill_busy_o == 0);

    check(idle_immed && clean_after && extra_ar == 0 && h.proto_ok,
          "P1-NEW-1C IBUF_RD0(IO) + ibuf_inval while !ic_ar_sent && !arready: ic_fill AR stable, 0 spurious IO read");
  }

  // ---- 1D: Control -- ic_fill_active=0, IBUF_RD0 driving ARVALID w/ ARREADY=0 + ibuf_inval=1 ----
  {
    IfHarness h;
    const uint64_t IO_PA = 0x10000100ULL;

    h.clear_inputs();
    h.dut.ibuf_refill_start_i = 1;
    h.dut.ibuf_refill_pc_i    = IO_PA;
    h.dut.imem_arready_i      = 0;
    h.tick();

    h.dut.ibuf_refill_start_i = 0;
    h.dut.eval();
    bool ibuf_driving_ar = (h.dut.imem_arvalid_o == 1) && (h.dut.imem_araddr_o == IO_PA) && (h.dut.imem_arlen_o == 0);

    // Abort while ARREADY=0: must enter IBUF_ABORT_DRAIN and hold ARVALID/ARADDR/ARLEN stable!
    h.dut.ibuf_inval_i   = 1;
    h.dut.imem_arready_i = 0;
    h.tick();

    h.dut.ibuf_inval_i = 0;
    bool held_stable = true;
    for (int i = 0; i < 3; ++i) {
      h.dut.imem_arready_i = 0;
      h.dut.eval();
      if (!(h.dut.ibuf_refill_busy_o == 1 && h.dut.imem_arvalid_o == 1 &&
            h.dut.imem_araddr_o == IO_PA && h.dut.imem_arlen_o == 0)) {
        held_stable = false;
      }
      h.tick();
    }

    // Accept AR, then return 1 R beat
    h.dut.imem_arready_i = 1;
    h.tick();
    h.dut.imem_arready_i = 0;
    h.dut.eval();
    bool waiting_r = (h.dut.ibuf_refill_busy_o == 1) && (h.dut.imem_arvalid_o == 0);

    h.dut.imem_rvalid_i = 1;
    h.dut.imem_rdata_i  = 0x0000001300000013ULL;
    h.dut.imem_rresp_i  = 0;
    h.dut.imem_rlast_i  = 1;
    h.tick();
    h.dut.imem_rvalid_i = 0;
    h.dut.imem_rlast_i  = 0;
    h.dut.eval();
    bool drained_clean = (h.dut.ibuf_refill_busy_o == 0) && (h.dut.imem_arvalid_o == 0);

    check(ibuf_driving_ar && held_stable && waiting_r && drained_clean && h.proto_ok,
          "P1-NEW-1D Control (!ic_fill_active): IBUF_RD0 abort holds ARVALID/ARADDR stable & drains cleanly");
  }

  std::printf("\n[V55_IF_P1NEW1 %s] SUMMARY: %d PASS, %d FAIL\n", tag, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
