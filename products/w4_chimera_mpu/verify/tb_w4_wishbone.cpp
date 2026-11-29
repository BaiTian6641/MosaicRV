// ============================================================================
// tb_w4_wishbone.cpp -- Live Verilator Product Boot Testbench for
// `w4_chimera_mpu_wishbone_top` (64-bit Wishbone B4 Pipelined Master + Live
// `mosaic_ztso_snoop`).
//
// Boots the full RV64GC + RVA23 + RVV 1.0 + Zacas/Zabha/Zalasr/Ztso suite
// over a real Wishbone B4 Pipelined memory slave with STALL backpressure,
// enforces Wishbone B4 protocol checks every cycle, injects coherent snoops
// under both RVWMO and dynamic Ztso, and verifies all golden outputs.
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>

#include "Vw4_chimera_mpu_wishbone_top.h"
#include "tb_w4_common.h"

namespace {

constexpr uint64_t kMaxCycles = 250000;

struct WbMonitor {
  bool     prev_stalled = false;
  uint8_t  prev_we = 0;
  uint64_t prev_adr = 0;
  uint64_t prev_dat = 0;
  uint8_t  prev_sel = 0;
  uint8_t  prev_lock = 0;

  uint64_t txns = 0;
  uint64_t lock_txns = 0;
  uint64_t proto_errors = 0;

  void Check(const Vw4_chimera_mpu_wishbone_top& dut, bool in_reset) {
    if (in_reset) {
      prev_stalled = false;
      return;
    }
    if (dut.wb_stb_o && !dut.wb_cyc_o) {
      std::fprintf(stderr, "WB B4 PROTOCOL ERROR: STB asserted without CYC\n");
      ++proto_errors;
    }
    if (dut.wb_lock_o && !dut.wb_cyc_o) {
      std::fprintf(stderr, "WB B4 PROTOCOL ERROR: LOCK asserted without CYC\n");
      ++proto_errors;
    }
    if (prev_stalled) {
      if (!dut.wb_cyc_o || !dut.wb_stb_o || dut.wb_we_o != prev_we ||
          dut.wb_adr_o != prev_adr || dut.wb_dat_o != prev_dat ||
          dut.wb_sel_o != prev_sel || dut.wb_lock_o != prev_lock) {
        std::fprintf(stderr, "WB B4 PROTOCOL ERROR: Bus signals changed while STALL\n");
        ++proto_errors;
      }
    }
    prev_stalled = (dut.wb_cyc_o && dut.wb_stb_o && dut.wb_stall_i);
    prev_we      = dut.wb_we_o;
    prev_adr     = dut.wb_adr_o;
    prev_dat     = dut.wb_dat_o;
    prev_sel     = dut.wb_sel_o;
    prev_lock    = dut.wb_lock_o;

    if (dut.wb_cyc_o && dut.wb_stb_o && !dut.wb_stall_i) {
      ++txns;
      if (dut.wb_lock_o) ++lock_txns;
    }
  }
};

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  auto dut = std::make_unique<Vw4_chimera_mpu_wishbone_top>();
  w4_tb::FlatRam ram;
  w4_tb::BuildProductBootImage(&ram);

  dut->clk_i              = 0;
  dut->rst_ni             = 0;
  dut->cache_en_i         = 0;
  dut->fab_dyn_i          = 0;
  dut->fab_sched_mode_i   = 0;
  dut->fe_bpu_en_i        = 0;
  dut->fe_fast_fetch_en_i = 0;
  dut->ztso_force_en_i    = 0;
  dut->snoop_inv_valid_i  = 0;
  dut->snoop_inv_all_i    = 0;
  dut->snoop_inv_pa_i     = 0;
  dut->irq_msip_i         = 0;
  dut->irq_mtip_i         = 0;
  dut->irq_meip_i         = 0;
  dut->irq_seip_i         = 0;
  dut->mtime_i            = 0;

  // Wishbone B4 Pipelined Slave state
  bool     wb_active = false;
  int      wb_delay  = 0;
  uint64_t wb_rdata  = 0;
  bool     wb_err    = false;

  bool     snoop0_injected    = false;
  bool     snoop1_injected    = false;
  uint32_t snoop0_replays_at  = 0;
  bool     saw_ztso_replay    = false;
  bool     pending_snoop      = false;
  uint64_t pending_snoop_pa   = 0;
  uint64_t drain_after_tohost = 0;

  WbMonitor mon;
  uint64_t cyc = 0;

  for (; cyc < kMaxCycles; cyc++) {
    const bool in_reset = (cyc < 6);
    dut->rst_ni  = in_reset ? 0 : 1;
    dut->mtime_i = 0x100000000ull + cyc;

    // Periodic realistic STALL backpressure
    const bool stall_now = (wb_active || ((cyc % 4) == 0));
    dut->wb_stall_i = (!in_reset && stall_now) ? 1 : 0;
    dut->wb_ack_i   = (!in_reset && wb_active && (wb_delay == 0) && !wb_err) ? 1 : 0;
    dut->wb_err_i   = (!in_reset && wb_active && (wb_delay == 0) &&  wb_err) ? 1 : 0;
    dut->wb_dat_i   = wb_rdata;

    dut->snoop_inv_valid_i = pending_snoop ? 1 : 0;
    dut->snoop_inv_all_i   = 0;
    dut->snoop_inv_pa_i    = pending_snoop_pa;

    dut->eval();

    if (!in_reset) {
      mon.Check(*dut, in_reset);
      if (dut->trap_valid_o) {
        std::fprintf(stderr, "UNEXPECTED TRAP at cyc=%llu cause=0x%llx tval=0x%llx epc=0x%llx\n",
                     static_cast<unsigned long long>(cyc),
                     static_cast<unsigned long long>(dut->trap_cause_o),
                     static_cast<unsigned long long>(dut->trap_tval_o),
                     static_cast<unsigned long long>(dut->trap_epc_o));
        return 1;
      }
      if (dut->ztso_replay_valid_o) {
        saw_ztso_replay = true;
      }
    }

    pending_snoop = false;

    if (!in_reset) {
      if (wb_active) {
        if (wb_delay > 0) {
          --wb_delay;
        } else {
          // ACK or ERR was driven this cycle
          wb_active = false;
        }
      }
      if (!wb_active && dut->wb_cyc_o && dut->wb_stb_o && !dut->wb_stall_i) {
        wb_active = true;
        wb_delay  = 1;
        if (dut->wb_we_o) {
          const bool ok_w = ram.Write64Strobe(dut->wb_adr_o, dut->wb_dat_o, dut->wb_sel_o);
          wb_rdata = 0;
          wb_err   = !ok_w;
        } else {
          bool fault = false;
          wb_rdata = ram.Read64Aligned(dut->wb_adr_o, &fault);
          wb_err   = fault;

          const uint64_t line = dut->wb_adr_o & ~63ull;
          if (!snoop0_injected && (line == w4_tb::kSnoopLine0)) {
            snoop0_injected   = true;
            pending_snoop     = true;
            pending_snoop_pa  = w4_tb::kSnoopLine0;
            wb_delay          = 3;
            snoop0_replays_at = dut->ztso_replay_ctr_o;
          } else if (!snoop1_injected && (line == w4_tb::kSnoopLine1) && dut->ztso_en_o) {
            snoop1_injected  = true;
            pending_snoop    = true;
            pending_snoop_pa = w4_tb::kSnoopLine1;
            wb_delay         = 3;
          }
        }
      }
    }

    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();

    if (ram.tohost_written()) {
      if (++drain_after_tohost >= 16) break;
    }
  }

  if (!ram.tohost_written() || ram.tohost_val() != 1) {
    std::fprintf(stderr, "FAIL [Wishbone]: did not reach ToHost=1 within %llu cycles (commit=%u)\n",
                 static_cast<unsigned long long>(cyc), dut->commit_ctr_o);
    return 1;
  }

  bool pass = true;
  pass &= w4_tb::VerifyGoldenResults(ram);
  if (dut->product_id_o != 0x57344D50u) {
    std::fprintf(stderr, "FAIL [Wishbone]: product_id_o=0x%08x != 0x57344D50\n", dut->product_id_o);
    pass = false;
  }
  if (dut->vec_vlenb_o != 16u || dut->vec_retire_ctr_o == 0 || dut->vec_elem_ctr_o < 4) {
    std::fprintf(stderr, "FAIL [Wishbone]: RVV 1.0 telemetry mismatch (vlenb=%llu ret=%u elem=%u)\n",
                 static_cast<unsigned long long>(dut->vec_vlenb_o),
                 dut->vec_retire_ctr_o, dut->vec_elem_ctr_o);
    pass = false;
  }
  if (mon.proto_errors != 0 || mon.lock_txns == 0) {
    std::fprintf(stderr, "FAIL [Wishbone]: proto_errors=%llu lock_txns=%llu\n",
                 static_cast<unsigned long long>(mon.proto_errors),
                 static_cast<unsigned long long>(mon.lock_txns));
    pass = false;
  }
  if (!snoop0_injected || snoop0_replays_at != 0) {
    std::fprintf(stderr, "FAIL [Wishbone]: RVWMO snoop check failed (inj=%d replays=%u)\n",
                 snoop0_injected ? 1 : 0, snoop0_replays_at);
    pass = false;
  }
  if (!snoop1_injected || !saw_ztso_replay || dut->ztso_replay_ctr_o < 1) {
    std::fprintf(stderr, "FAIL [Wishbone]: Ztso live snoop check failed (inj=%d saw=%d ctr=%u)\n",
                 snoop1_injected ? 1 : 0, saw_ztso_replay ? 1 : 0, dut->ztso_replay_ctr_o);
    pass = false;
  }

  if (!pass) return 1;

  std::printf(
      "PASS [w4_chimera_mpu_wishbone_top]: cycles=%llu commits=%u vec_ret=%u vec_elem=%u "
      "wb_txns=%llu wb_lock=%llu ztso_replays=%u proto_err=0\n",
      static_cast<unsigned long long>(cyc), dut->commit_ctr_o,
      dut->vec_retire_ctr_o, dut->vec_elem_ctr_o,
      static_cast<unsigned long long>(mon.txns),
      static_cast<unsigned long long>(mon.lock_txns),
      dut->ztso_replay_ctr_o);
  return 0;
}
