// ============================================================================
// tb_w4_axi4.cpp -- Live Verilator Product Boot Testbench for
// `w4_chimera_mpu_axi4_top` (64-bit AMBA AXI4 Master + Live `mosaic_ztso_snoop`).
//
// Boots a real RV64GC + RVA23 + RVV 1.0 + Zacas/Zabha/Zalasr/Ztso program
// across a full AXI4 slave memory model with backpressure, enforces AXI4
// protocol assertions every cycle, injects coherent snoops during both RVWMO
// (`mcfg_ztso=0`) and dynamic Ztso (`mcfg_ztso=1`), and verifies all golden
// architectural & telemetry outputs.
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>

#include "Vw4_chimera_mpu_axi4_top.h"
#include "tb_w4_common.h"

namespace {

constexpr uint64_t kMaxCycles = 250000;

struct AxiMonitor {
  bool ar_prev_stall = false;
  uint64_t ar_prev_addr = 0;
  uint8_t ar_prev_id = 0;
  uint8_t ar_prev_size = 0;
  uint8_t ar_prev_lock = 0;

  bool aw_prev_stall = false;
  uint64_t aw_prev_addr = 0;
  uint8_t aw_prev_id = 0;

  bool w_prev_stall = false;
  uint64_t w_prev_data = 0;
  uint8_t w_prev_strb = 0;

  uint64_t ar_beats = 0;
  uint64_t aw_beats = 0;
  uint64_t w_beats = 0;
  uint64_t lock_beats = 0;
  uint64_t proto_errors = 0;

  void Check(const Vw4_chimera_mpu_axi4_top& dut, bool in_reset) {
    if (in_reset) {
      ar_prev_stall = aw_prev_stall = w_prev_stall = false;
      return;
    }
    if (ar_prev_stall) {
      if (!dut.m_axi_arvalid_o || dut.m_axi_araddr_o != ar_prev_addr ||
          dut.m_axi_arid_o != ar_prev_id || dut.m_axi_arsize_o != ar_prev_size ||
          dut.m_axi_arlock_o != ar_prev_lock) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: AR channel changed while !ARREADY\n");
        ++proto_errors;
      }
    }
    if (aw_prev_stall) {
      if (!dut.m_axi_awvalid_o || dut.m_axi_awaddr_o != aw_prev_addr ||
          dut.m_axi_awid_o != aw_prev_id) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: AW channel changed while !AWREADY\n");
        ++proto_errors;
      }
    }
    if (w_prev_stall) {
      if (!dut.m_axi_wvalid_o || dut.m_axi_wdata_o != w_prev_data ||
          dut.m_axi_wstrb_o != w_prev_strb || !dut.m_axi_wlast_o) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: W channel changed while !WREADY\n");
        ++proto_errors;
      }
    }
    ar_prev_stall = (dut.m_axi_arvalid_o && !dut.m_axi_arready_i);
    ar_prev_addr  = dut.m_axi_araddr_o;
    ar_prev_id    = dut.m_axi_arid_o;
    ar_prev_size  = dut.m_axi_arsize_o;
    ar_prev_lock  = dut.m_axi_arlock_o;

    aw_prev_stall = (dut.m_axi_awvalid_o && !dut.m_axi_awready_i);
    aw_prev_addr  = dut.m_axi_awaddr_o;
    aw_prev_id    = dut.m_axi_awid_o;

    w_prev_stall  = (dut.m_axi_wvalid_o && !dut.m_axi_wready_i);
    w_prev_data   = dut.m_axi_wdata_o;
    w_prev_strb   = dut.m_axi_wstrb_o;

    if (dut.m_axi_arvalid_o && dut.m_axi_arready_i) {
      ++ar_beats;
      if (dut.m_axi_arlock_o) ++lock_beats;
    }
    if (dut.m_axi_awvalid_o && dut.m_axi_awready_i) {
      ++aw_beats;
      if (dut.m_axi_awlock_o) ++lock_beats;
    }
    if (dut.m_axi_wvalid_o && dut.m_axi_wready_i) {
      ++w_beats;
    }
  }
};

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  auto dut = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  w4_tb::FlatRam ram;
  w4_tb::BuildProductBootImage(&ram);

  // Tie off static runtime controls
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

  // AXI4 Slave state
  bool     rd_active = false;
  int      rd_delay  = 0;
  uint8_t  rd_id     = 0;
  uint64_t rd_data   = 0;
  uint8_t  rd_resp   = 0;

  bool     aw_captured = false;
  bool     w_captured  = false;
  uint8_t  wr_id       = 0;
  uint64_t wr_addr     = 0;
  uint8_t  wr_lock     = 0;
  uint64_t wr_data     = 0;
  uint8_t  wr_strb     = 0;
  bool     b_active    = false;
  int      b_delay     = 0;
  uint8_t  b_id        = 0;
  uint8_t  b_resp      = 0;

  // Coherent snoop injection tracking
  bool     snoop0_injected    = false;
  bool     snoop1_injected    = false;
  uint32_t snoop0_replays_at  = 0;
  bool     saw_ztso_replay    = false;
  bool     pending_snoop      = false;
  uint64_t pending_snoop_pa   = 0;
  uint64_t drain_after_tohost = 0;

  AxiMonitor mon;
  uint64_t cyc = 0;

  for (; cyc < kMaxCycles; cyc++) {
    const bool in_reset = (cyc < 6);
    dut->rst_ni  = in_reset ? 0 : 1;
    dut->mtime_i = 0x100000000ull + cyc;

    // Periodic realistic AXI4 backpressure (stresses AW-before-W & W-before-AW!)
    const bool allow_ar = ((cyc % 5) != 0);
    const bool allow_aw = ((cyc % 3) != 0);
    const bool allow_w  = ((cyc % 4) != 0);

    dut->m_axi_arready_i = (!in_reset && !rd_active && allow_ar) ? 1 : 0;
    dut->m_axi_awready_i = (!in_reset && !aw_captured && !b_active && allow_aw) ? 1 : 0;
    dut->m_axi_wready_i  = (!in_reset && !w_captured  && !b_active && allow_w)  ? 1 : 0;

    dut->m_axi_rvalid_i  = (!in_reset && rd_active && (rd_delay == 0)) ? 1 : 0;
    dut->m_axi_rid_i     = rd_id;
    dut->m_axi_rdata_i   = rd_data;
    dut->m_axi_rresp_i   = rd_resp;
    dut->m_axi_rlast_i   = 1;

    dut->m_axi_bvalid_i  = (!in_reset && b_active && (b_delay == 0)) ? 1 : 0;
    dut->m_axi_bid_i     = b_id;
    dut->m_axi_bresp_i   = b_resp;

    // Drive scheduled 1-cycle snoop invalidation pulse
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

    // Advance AXI4 Read Channel
    if (!in_reset) {
      if (rd_active) {
        if (rd_delay > 0) {
          --rd_delay;
        } else if (dut->m_axi_rvalid_i && dut->m_axi_rready_o) {
          rd_active = false;
        }
      }
      if (!rd_active && dut->m_axi_arvalid_o && dut->m_axi_arready_i) {
        bool fault = false;
        rd_data   = ram.Read64Aligned(dut->m_axi_araddr_o, &fault);
        rd_id     = dut->m_axi_arid_o;
        rd_resp   = fault ? 2 : (dut->m_axi_arlock_o ? 1 : 0);
        rd_active = true;
        rd_delay  = 1;

        // Detect data reads to RVWMO / Ztso snoop target cache lines
        if (dut->m_axi_arid_o == 1) {
          const uint64_t line = dut->m_axi_araddr_o & ~63ull;
          if (!snoop0_injected && (line == w4_tb::kSnoopLine0)) {
            snoop0_injected   = true;
            pending_snoop     = true;
            pending_snoop_pa  = w4_tb::kSnoopLine0;
            rd_delay          = 3; // keep load in flight during snoop
            snoop0_replays_at = dut->ztso_replay_ctr_o;
          } else if (!snoop1_injected && (line == w4_tb::kSnoopLine1) && dut->ztso_en_o) {
            snoop1_injected  = true;
            pending_snoop    = true;
            pending_snoop_pa = w4_tb::kSnoopLine1;
            rd_delay         = 3; // keep load in flight so mosaic_ztso_snoop hits!
          }
        }
      }

      // Advance AXI4 Write Channels (supports decoupled AW & W)
      if (b_active) {
        if (b_delay > 0) {
          --b_delay;
        } else if (dut->m_axi_bvalid_i && dut->m_axi_bready_o) {
          b_active = false;
        }
      }
      if (!aw_captured && !b_active && dut->m_axi_awvalid_o && dut->m_axi_awready_i) {
        aw_captured = true;
        wr_id       = dut->m_axi_awid_o;
        wr_addr     = dut->m_axi_awaddr_o;
        wr_lock     = dut->m_axi_awlock_o;
      }
      if (!w_captured && !b_active && dut->m_axi_wvalid_o && dut->m_axi_wready_i) {
        w_captured = true;
        wr_data    = dut->m_axi_wdata_o;
        wr_strb    = dut->m_axi_wstrb_o;
      }
      if (aw_captured && w_captured && !b_active) {
        const bool ok_w = ram.Write64Strobe(wr_addr, wr_data, wr_strb);
        b_active    = true;
        b_delay     = 1;
        b_id        = wr_id;
        b_resp      = ok_w ? (wr_lock ? 1 : 0) : 2;
        aw_captured = false;
        w_captured  = false;
      }
    }

    // Clock edge
    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();

    if (ram.tohost_written()) {
      if (++drain_after_tohost >= 16) break;
    }
  }

  if (!ram.tohost_written() || ram.tohost_val() != 1) {
    std::fprintf(stderr, "FAIL [AXI4]: did not reach ToHost=1 within %llu cycles (commit=%u)\n",
                 static_cast<unsigned long long>(cyc), dut->commit_ctr_o);
    return 1;
  }

  bool pass = true;
  pass &= w4_tb::VerifyGoldenResults(ram);
  if (dut->product_id_o != 0x57344D50u) {
    std::fprintf(stderr, "FAIL [AXI4]: product_id_o=0x%08x != 0x57344D50\n", dut->product_id_o);
    pass = false;
  }
  if (dut->vec_vlenb_o != 16u || dut->vec_retire_ctr_o == 0 || dut->vec_elem_ctr_o < 4) {
    std::fprintf(stderr, "FAIL [AXI4]: RVV 1.0 telemetry mismatch (vlenb=%llu ret=%u elem=%u)\n",
                 static_cast<unsigned long long>(dut->vec_vlenb_o),
                 dut->vec_retire_ctr_o, dut->vec_elem_ctr_o);
    pass = false;
  }
  if (mon.proto_errors != 0 || mon.lock_beats == 0) {
    std::fprintf(stderr, "FAIL [AXI4]: proto_errors=%llu lock_beats=%llu\n",
                 static_cast<unsigned long long>(mon.proto_errors),
                 static_cast<unsigned long long>(mon.lock_beats));
    pass = false;
  }
  if (!snoop0_injected || snoop0_replays_at != 0) {
    std::fprintf(stderr, "FAIL [AXI4]: RVWMO snoop check failed (inj=%d replays=%u)\n",
                 snoop0_injected ? 1 : 0, snoop0_replays_at);
    pass = false;
  }
  if (!snoop1_injected || !saw_ztso_replay || dut->ztso_replay_ctr_o < 1) {
    std::fprintf(stderr, "FAIL [AXI4]: Ztso live snoop check failed (inj=%d saw=%d ctr=%u)\n",
                 snoop1_injected ? 1 : 0, saw_ztso_replay ? 1 : 0, dut->ztso_replay_ctr_o);
    pass = false;
  }

  if (!pass) return 1;

  std::printf(
      "PASS [w4_chimera_mpu_axi4_top]: cycles=%llu commits=%u vec_ret=%u vec_elem=%u "
      "axi_ar=%llu axi_aw=%llu axi_lock=%llu ztso_replays=%u proto_err=0\n",
      static_cast<unsigned long long>(cyc), dut->commit_ctr_o,
      dut->vec_retire_ctr_o, dut->vec_elem_ctr_o,
      static_cast<unsigned long long>(mon.ar_beats),
      static_cast<unsigned long long>(mon.aw_beats),
      static_cast<unsigned long long>(mon.lock_beats),
      dut->ztso_replay_ctr_o);
  return 0;
}
