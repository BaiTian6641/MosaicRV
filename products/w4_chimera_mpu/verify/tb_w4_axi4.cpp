// ============================================================================
// tb_w4_axi4.cpp -- Live Verilator Product Regression & ELF Runner for
// `w4_chimera_mpu_axi4_top` (64-bit AMBA AXI4 Master + Live `mosaic_ztso_snoop`).
//
// Default mode (no --elf): runs ALL 4 product-level suites back-to-back:
//   1. Elaborated SKU geometry lock check against `w4_sku_expected.h`
//   2. Full RV64GC + RVA23 + RVV 1.0 + Zacas/Zabha/Zalasr/Ztso snoop boot
//   3. 4-offset unaligned fetch (PC % 8 in {0,2,4,6} & PC % 64 == 62) across
//      all 3 frontend switch profiles: (0/0/0), (1/0/0), and (1/1/1)
//   4. Independent MEIP/SEIP + mip read-visibility + mideleg[9] S-mode trap
//
// ELF mode (`--elf <path> [--cache 0|1] [--bpu 0|1] [--fast 0|1]
//            [--sig0..3 <hex>] [--max-cycles N]`): loads any RV64 ELF64 binary
// and cross-checks all 4 frozen Spike signature words at 0x80000400.
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>

#include "Vw4_chimera_mpu_axi4_top.h"
#include "Vw4_chimera_mpu_axi4_top___024root.h"
#include "tb_w4_common.h"

namespace {

struct AxiMonitor {
  bool ar_prev_stall = false;
  uint64_t ar_prev_addr = 0;
  uint8_t ar_prev_id = 0;
  uint8_t ar_prev_len = 0;
  uint8_t ar_prev_size = 0;
  uint8_t ar_prev_lock = 0;

  bool aw_prev_stall = false;
  uint64_t aw_prev_addr = 0;
  uint8_t aw_prev_id = 0;
  uint8_t aw_prev_len = 0;

  bool w_prev_stall = false;
  uint64_t w_prev_data = 0;
  uint8_t w_prev_strb = 0;
  uint8_t w_prev_last = 0;

  uint64_t ar_beats = 0;
  uint64_t aw_beats = 0;
  uint64_t w_beats = 0;
  uint64_t ar_burst8 = 0;
  uint64_t aw_burst8 = 0;
  uint64_t lock_beats = 0;
  uint64_t proto_errors = 0;

  void Check(const Vw4_chimera_mpu_axi4_top& dut, bool in_reset) {
    if (in_reset) {
      ar_prev_stall = aw_prev_stall = w_prev_stall = false;
      return;
    }
    if (ar_prev_stall) {
      if (!dut.m_axi_arvalid_o || dut.m_axi_araddr_o != ar_prev_addr ||
          dut.m_axi_arid_o != ar_prev_id || dut.m_axi_arlen_o != ar_prev_len ||
          dut.m_axi_arsize_o != ar_prev_size || dut.m_axi_arlock_o != ar_prev_lock) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: AR channel changed while !ARREADY\n");
        ++proto_errors;
      }
    }
    if (aw_prev_stall) {
      if (!dut.m_axi_awvalid_o || dut.m_axi_awaddr_o != aw_prev_addr ||
          dut.m_axi_awid_o != aw_prev_id || dut.m_axi_awlen_o != aw_prev_len) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: AW channel changed while !AWREADY\n");
        ++proto_errors;
      }
    }
    if (w_prev_stall) {
      if (!dut.m_axi_wvalid_o || dut.m_axi_wdata_o != w_prev_data ||
          dut.m_axi_wstrb_o != w_prev_strb || dut.m_axi_wlast_o != w_prev_last) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: W channel changed while !WREADY\n");
        ++proto_errors;
      }
    }
    ar_prev_stall = (dut.m_axi_arvalid_o && !dut.m_axi_arready_i);
    ar_prev_addr  = dut.m_axi_araddr_o;
    ar_prev_id    = dut.m_axi_arid_o;
    ar_prev_len   = dut.m_axi_arlen_o;
    ar_prev_size  = dut.m_axi_arsize_o;
    ar_prev_lock  = dut.m_axi_arlock_o;

    aw_prev_stall = (dut.m_axi_awvalid_o && !dut.m_axi_awready_i);
    aw_prev_addr  = dut.m_axi_awaddr_o;
    aw_prev_id    = dut.m_axi_awid_o;
    aw_prev_len   = dut.m_axi_awlen_o;

    w_prev_stall  = (dut.m_axi_wvalid_o && !dut.m_axi_wready_i);
    w_prev_data   = dut.m_axi_wdata_o;
    w_prev_strb   = dut.m_axi_wstrb_o;
    w_prev_last   = dut.m_axi_wlast_o;

    if (dut.m_axi_arvalid_o && dut.m_axi_arready_i) {
      ++ar_beats;
      if (dut.m_axi_arlen_o == 7) ++ar_burst8;
      if (dut.m_axi_arlock_o) ++lock_beats;
      const uint64_t bytes = (static_cast<uint64_t>(dut.m_axi_arlen_o) + 1ull)
                             << dut.m_axi_arsize_o;
      if (dut.m_axi_arlen_o > 0 && ((dut.m_axi_araddr_o & 0xFFFull) + bytes) > 4096ull) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: AR burst crosses 4KiB boundary\n");
        ++proto_errors;
      }
    }
    if (dut.m_axi_awvalid_o && dut.m_axi_awready_i) {
      ++aw_beats;
      if (dut.m_axi_awlen_o == 7) ++aw_burst8;
      if (dut.m_axi_awlock_o) ++lock_beats;
      const uint64_t bytes = (static_cast<uint64_t>(dut.m_axi_awlen_o) + 1ull)
                             << dut.m_axi_awsize_o;
      if (dut.m_axi_awlen_o > 0 && ((dut.m_axi_awaddr_o & 0xFFFull) + bytes) > 4096ull) {
        std::fprintf(stderr, "AXI4 PROTOCOL ERROR: AW burst crosses 4KiB boundary\n");
        ++proto_errors;
      }
    }
    if (dut.m_axi_wvalid_o && dut.m_axi_wready_i) {
      ++w_beats;
    }
  }
};

struct RunCfg {
  const char* name = "run";
  uint8_t cache_en = 0;
  uint8_t bpu_en = 0;
  uint8_t fast_fetch_en = 0;
  bool enable_snoop = false;
  bool enable_doorbell_irq = false;
  bool enable_excl_monitor = false;
  uint64_t excl_contend_addr = 0;
  uint64_t excl_contend_val = 0;
  uint64_t excl_slverr_addr = 0;
  uint64_t excl_decerr_addr = 0;
  uint64_t excl_lrsc_snoop_addr = 0;
  bool allow_traps = false;
  bool stress_backpressure = true;
  uint64_t max_cycles = 250000;
};

struct RunStats {
  bool ok = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint32_t vec_ret = 0;
  uint32_t vec_elem = 0;
  uint64_t vec_vlenb = 0;
  uint32_t ztso_replays = 0;
  uint32_t snoop0_replays_at = 0;
  bool snoop0_injected = false;
  bool snoop1_injected = false;
  bool saw_ztso_replay = false;
  bool excl_contend_injected = false;
  uint32_t excl_wr_exok = 0;
  uint32_t excl_wr_ok_fail = 0;
  uint32_t excl_wr_slverr = 0;
  uint32_t excl_wr_decerr = 0;
  uint32_t excl_rsp_mismatch = 0;
  uint64_t ar_beats = 0;
  uint64_t aw_beats = 0;
  uint64_t ar_burst8 = 0;
  uint64_t aw_burst8 = 0;
  uint64_t lock_beats = 0;
  uint64_t proto_errors = 0;
  uint32_t traps_seen = 0;
};

RunStats RunAxi4Sim(w4_tb::FlatRam* ram, const RunCfg& cfg) {
  auto dut = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  RunStats st;

  dut->clk_i              = 0;
  dut->rst_ni             = 0;
  dut->cache_en_i         = cfg.cache_en;
  dut->fab_dyn_i          = 0;
  dut->fab_sched_mode_i   = 0;
  dut->fe_bpu_en_i        = cfg.bpu_en;
  dut->fe_fast_fetch_en_i = cfg.fast_fetch_en;
  dut->ztso_force_en_i    = 0;
  dut->snoop_inv_valid_i  = 0;
  dut->snoop_inv_all_i    = 0;
  dut->snoop_inv_pa_i     = 0;
  dut->irq_msip_i         = 0;
  dut->irq_mtip_i         = 0;
  dut->irq_meip_i         = 0;
  dut->irq_seip_i         = 0;
  dut->mtime_i            = 0;
  dut->eval();

  if (!w4_tb::VerifySkuGeometry(*dut, cfg.name)) {
    return st;
  }

  struct AxiRdTxn {
    uint8_t  id    = 0;
    uint64_t addr  = 0;
    uint8_t  len   = 0;
    uint8_t  beat  = 0;
    uint8_t  lock  = 0;
    int      delay = 0;
  };
  std::deque<AxiRdTxn> rd_q;

  bool     aw_captured = false;
  bool     w_last_seen = false;
  uint8_t  wr_id       = 0;
  uint64_t wr_addr     = 0;
  uint8_t  wr_len      = 0;
  uint8_t  wr_lock     = 0;
  uint64_t wr_data_buf[8] = {0};
  uint8_t  wr_strb_buf[8] = {0};
  uint8_t  wr_w_cnt    = 0;
  bool     b_active    = false;
  int      b_delay     = 0;
  uint8_t  b_id        = 0;
  uint8_t  b_resp      = 0;
  bool     b_is_excl   = false;

  bool     ex_mon_valid       = false;
  uint8_t  ex_mon_id          = 0;
  uint64_t ex_mon_addr        = 0;
  bool     lrsc_snoop_done    = false;
  int      lrsc_snoop_delay   = 0;
  bool     wait_excl_rsp      = false;
  uint8_t  wait_excl_bresp    = 0;

  bool     pending_snoop      = false;
  uint64_t pending_snoop_pa   = 0;
  uint64_t drain_after_tohost = 0;
  uint8_t  irq_meip_drv       = 0;
  uint8_t  irq_seip_drv       = 0;

  AxiMonitor mon;
  uint64_t cyc = 0;

  for (; cyc < cfg.max_cycles; cyc++) {
    const bool in_reset = (cyc < 6);
    dut->rst_ni             = in_reset ? 0 : 1;
    dut->cache_en_i         = cfg.cache_en;
    dut->fab_dyn_i          = cfg.fast_fetch_en;
    dut->fab_sched_mode_i   = 0;
    dut->fe_bpu_en_i        = cfg.bpu_en;
    dut->fe_fast_fetch_en_i = cfg.fast_fetch_en;
    dut->ztso_force_en_i    = 0;
    dut->mtime_i            = 0x100000000ull + cyc;
    dut->irq_meip_i         = irq_meip_drv;
    dut->irq_seip_i         = irq_seip_drv;

    const bool allow_ar = !cfg.stress_backpressure || ((cyc % 5) != 0);
    const bool allow_aw = !cfg.stress_backpressure || ((cyc % 3) != 0);
    const bool allow_w  = !cfg.stress_backpressure || ((cyc % 4) != 0);

    dut->m_axi_arready_i = (!in_reset && (rd_q.size() < 4u) && allow_ar) ? 1 : 0;
    dut->m_axi_awready_i = (!in_reset && !aw_captured && !b_active && allow_aw) ? 1 : 0;
    dut->m_axi_wready_i  = (!in_reset && !w_last_seen && (wr_w_cnt < 8u) && !b_active && allow_w) ? 1 : 0;

    if (!in_reset && !rd_q.empty() && (rd_q.front().delay == 0)) {
      const AxiRdTxn& r = rd_q.front();
      bool fault = false;
      const uint64_t beat_addr = r.addr + static_cast<uint64_t>(r.beat) * 8ull;
      dut->m_axi_rvalid_i = 1;
      dut->m_axi_rid_i    = r.id;
      dut->m_axi_rdata_i  = ram->Read64Aligned(beat_addr, &fault);
      dut->m_axi_rresp_i  = fault ? 2 : (r.lock ? 1 : 0);
      dut->m_axi_rlast_i  = (r.beat == r.len) ? 1 : 0;
    } else {
      dut->m_axi_rvalid_i = 0;
      dut->m_axi_rid_i    = 0;
      dut->m_axi_rdata_i  = 0;
      dut->m_axi_rresp_i  = 0;
      dut->m_axi_rlast_i  = 0;
    }

    dut->m_axi_bvalid_i  = (!in_reset && b_active && (b_delay == 0)) ? 1 : 0;
    dut->m_axi_bid_i     = b_id;
    dut->m_axi_bresp_i   = b_resp;

    dut->snoop_inv_valid_i = pending_snoop ? 1 : 0;
    dut->snoop_inv_all_i   = 0;
    dut->snoop_inv_pa_i    = pending_snoop_pa;

    dut->eval();

    if (!in_reset) {
      mon.Check(*dut, in_reset);
      if (dut->trap_valid_o) {
        ++st.traps_seen;
        if (!cfg.allow_traps) {
          std::fprintf(stderr,
                       "FAIL [%s]: UNEXPECTED TRAP at cyc=%llu cause=0x%llx tval=0x%llx epc=0x%llx\n",
                       cfg.name, static_cast<unsigned long long>(cyc),
                       static_cast<unsigned long long>(dut->trap_cause_o),
                       static_cast<unsigned long long>(dut->trap_tval_o),
                       static_cast<unsigned long long>(dut->trap_epc_o));
          return st;
        }
      }
      if (dut->ztso_replay_valid_o) {
        st.saw_ztso_replay = true;
      }
      if (cfg.enable_excl_monitor && wait_excl_rsp &&
          (dut->rootp->w4_chimera_mpu_axi4_top__DOT__u_axi4_bridge__DOT__wr_state_q == 4u) &&
          dut->rootp->w4_chimera_mpu_axi4_top__DOT__dmem_rsp_valid &&
          dut->rootp->w4_chimera_mpu_axi4_top__DOT__dmem_rsp_ready) {
        const uint64_t rdata =
            dut->rootp->w4_chimera_mpu_axi4_top__DOT__u_axi4_bridge__DOT__wr_rsp_exfail_q ? 1ull : 0ull;
        const bool fault =
            dut->rootp->w4_chimera_mpu_axi4_top__DOT__u_axi4_bridge__DOT__wr_rsp_fault_q != 0;
        if (wait_excl_bresp == 1u) {
          if (!fault && rdata == 0ull) ++st.excl_wr_exok;
          else ++st.excl_rsp_mismatch;
        } else if (wait_excl_bresp == 0u) {
          if (!fault && rdata == 1ull) ++st.excl_wr_ok_fail;
          else ++st.excl_rsp_mismatch;
        } else if (wait_excl_bresp == 2u) {
          if (fault && rdata == 0ull) ++st.excl_wr_slverr;
          else ++st.excl_rsp_mismatch;
        } else if (wait_excl_bresp == 3u) {
          if (fault && rdata == 0ull) ++st.excl_wr_decerr;
          else ++st.excl_rsp_mismatch;
        }
        wait_excl_rsp = false;
      }
    }

    pending_snoop = false;
    if (!in_reset && lrsc_snoop_delay > 0) {
      --lrsc_snoop_delay;
      if (lrsc_snoop_delay == 0) {
        pending_snoop    = true;
        pending_snoop_pa = cfg.excl_lrsc_snoop_addr & ~63ull;
      }
    }

    if (!in_reset) {
      if (!rd_q.empty()) {
        if (rd_q.front().delay > 0) {
          --rd_q.front().delay;
        } else if (dut->m_axi_rvalid_i && dut->m_axi_rready_o) {
          if (rd_q.front().beat == rd_q.front().len) {
            if (cfg.enable_excl_monitor && !lrsc_snoop_done &&
                cfg.excl_lrsc_snoop_addr != 0 &&
                (rd_q.front().addr & ~63ull) == (cfg.excl_lrsc_snoop_addr & ~63ull) &&
                rd_q.front().id == 1) {
              lrsc_snoop_done  = true;
              lrsc_snoop_delay = 10; // let lr.d.aq commit and latch reservation before snooping
            }
            rd_q.pop_front();
          } else {
            ++rd_q.front().beat;
          }
        }
      }
      if (dut->m_axi_arvalid_o && dut->m_axi_arready_i) {
        AxiRdTxn r;
        r.id    = dut->m_axi_arid_o;
        r.addr  = dut->m_axi_araddr_o;
        r.len   = dut->m_axi_arlen_o;
        r.beat  = 0;
        r.lock  = dut->m_axi_arlock_o;
        r.delay = cfg.stress_backpressure ? 1 : 0;

        if (cfg.enable_excl_monitor && r.lock) {
          ex_mon_valid = true;
          ex_mon_id    = r.id;
          ex_mon_addr  = r.addr & ~7ull;
          if (!st.excl_contend_injected && cfg.excl_contend_addr != 0 &&
              ex_mon_addr == cfg.excl_contend_addr) {
            // Simulate a competing master updating the exclusive target between AR and AW.
            st.excl_contend_injected = true;
            ram->PutWord64(cfg.excl_contend_addr, cfg.excl_contend_val);
            ex_mon_valid = false;
          }
        }

        if (cfg.enable_snoop && dut->m_axi_arid_o == 1) {
          const uint64_t line = dut->m_axi_araddr_o & ~63ull;
          if (!st.snoop0_injected && (line == w4_tb::kSnoopLine0)) {
            st.snoop0_injected   = true;
            pending_snoop        = true;
            pending_snoop_pa     = w4_tb::kSnoopLine0;
            r.delay              = 3;
            st.snoop0_replays_at = dut->ztso_replay_ctr_o;
          } else if (!st.snoop1_injected && (line == w4_tb::kSnoopLine1) && dut->ztso_en_o) {
            st.snoop1_injected = true;
            pending_snoop      = true;
            pending_snoop_pa   = w4_tb::kSnoopLine1;
            r.delay            = 3;
          }
        }
        rd_q.push_back(r);
      }

      if (b_active) {
        if (b_delay > 0) {
          --b_delay;
        } else if (dut->m_axi_bvalid_i && dut->m_axi_bready_o) {
          if (cfg.enable_excl_monitor && b_is_excl) {
            wait_excl_rsp   = true;
            wait_excl_bresp = b_resp;
          }
          b_active  = false;
          b_is_excl = false;
        }
      }
      if (!aw_captured && !b_active && dut->m_axi_awvalid_o && dut->m_axi_awready_i) {
        aw_captured = true;
        wr_id       = dut->m_axi_awid_o;
        wr_addr     = dut->m_axi_awaddr_o;
        wr_len      = dut->m_axi_awlen_o;
        wr_lock     = dut->m_axi_awlock_o;
      }
      if (!w_last_seen && !b_active && dut->m_axi_wvalid_o && dut->m_axi_wready_i) {
        if (wr_w_cnt < 8u) {
          wr_data_buf[wr_w_cnt] = dut->m_axi_wdata_o;
          wr_strb_buf[wr_w_cnt] = dut->m_axi_wstrb_o;
          ++wr_w_cnt;
        } else {
          std::fprintf(stderr, "AXI4 PROTOCOL ERROR: W burst exceeded 8 beats\n");
          ++mon.proto_errors;
        }
        if (dut->m_axi_wlast_o) {
          w_last_seen = true;
        }
      }
      if (aw_captured && w_last_seen && !b_active) {
        if (wr_w_cnt != static_cast<uint8_t>(wr_len + 1u)) {
          std::fprintf(stderr,
                       "AXI4 PROTOCOL ERROR: WLAST count=%u != AWLEN+1=%u\n",
                       static_cast<unsigned>(wr_w_cnt),
                       static_cast<unsigned>(wr_len + 1u));
          ++mon.proto_errors;
        }
        bool ok_w = true;
        uint8_t next_bresp = 0;
        if (cfg.enable_excl_monitor && wr_lock) {
          const uint64_t a8 = wr_addr & ~7ull;
          if (cfg.excl_slverr_addr != 0 && a8 == cfg.excl_slverr_addr) {
            next_bresp = 2; // SLVERR bus error; memory untouched
          } else if (cfg.excl_decerr_addr != 0 && a8 == cfg.excl_decerr_addr) {
            next_bresp = 3; // DECERR bus error; memory untouched
          } else if (ex_mon_valid && (ex_mon_id == wr_id) && (ex_mon_addr == a8)) {
            for (uint8_t b = 0; b < wr_w_cnt; ++b) {
              ok_w &= ram->Write64Strobe(wr_addr + static_cast<uint64_t>(b) * 8ull,
                                         wr_data_buf[b], wr_strb_buf[b]);
            }
            ex_mon_valid = false;
            next_bresp   = ok_w ? 1 : 2; // EXOKAY on win
          } else {
            // AMBA AXI4 A7.2.4: exclusive monitor cleared -> OKAY (fail), memory untouched!
            next_bresp = 0;
          }
        } else {
          for (uint8_t b = 0; b < wr_w_cnt; ++b) {
            const uint64_t wa = wr_addr + static_cast<uint64_t>(b) * 8ull;
            if (cfg.enable_excl_monitor && ex_mon_valid && ((wa & ~7ull) == ex_mon_addr)) {
              ex_mon_valid = false;
            }
            ok_w &= ram->Write64Strobe(wa, wr_data_buf[b], wr_strb_buf[b]);
          }
          next_bresp = ok_w ? (wr_lock ? 1 : 0) : 2;
        }
        b_active    = true;
        b_delay     = cfg.stress_backpressure ? 1 : 0;
        b_id        = wr_id;
        b_resp      = next_bresp;
        b_is_excl   = (wr_lock != 0);
        aw_captured = false;
        w_last_seen = false;
        wr_w_cnt    = 0;

        if (cfg.enable_doorbell_irq && ram->doorbell_written()) {
          const uint64_t cmd = ram->doorbell_val();
          ram->ClearDoorbellFlag();
          if (cmd == 1) {
            irq_meip_drv = 1; irq_seip_drv = 0;
          } else if (cmd == 2) {
            irq_meip_drv = 0; irq_seip_drv = 0;
          } else if (cmd == 3) {
            irq_meip_drv = 0; irq_seip_drv = 1;
          } else if (cmd == 4) {
            irq_meip_drv = 0; irq_seip_drv = 0;
          }
        }
      }
    }

    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();

    if (ram->tohost_written()) {
      if (++drain_after_tohost >= 16) break;
    }
  }

  st.cycles       = cyc;
  st.commits      = dut->commit_ctr_o;
  st.vec_ret      = dut->vec_retire_ctr_o;
  st.vec_elem     = dut->vec_elem_ctr_o;
  st.vec_vlenb    = dut->vec_vlenb_o;
  st.ztso_replays = dut->ztso_replay_ctr_o;
  st.ar_beats     = mon.ar_beats;
  st.aw_beats     = mon.aw_beats;
  st.ar_burst8    = mon.ar_burst8;
  st.aw_burst8    = mon.aw_burst8;
  st.lock_beats   = mon.lock_beats;
  st.proto_errors = mon.proto_errors;

  if (!ram->tohost_written() || ram->tohost_val() != 1) {
    std::fprintf(stderr,
                 "FAIL [%s]: tohost=%d val=0x%llx after %llu cycles (commit=%u pc=0x%llx frame40=0x%llx frame48=0x%llx)\n",
                 cfg.name, ram->tohost_written() ? 1 : 0,
                 static_cast<unsigned long long>(ram->tohost_val()),
                 static_cast<unsigned long long>(cyc), dut->commit_ctr_o,
                 static_cast<unsigned long long>(dut->arch_pc_o),
                 static_cast<unsigned long long>(ram->GetWord64(w4_tb::kFrame + 0x40)),
                 static_cast<unsigned long long>(ram->GetWord64(w4_tb::kFrame + 0x48)));
    return st;
  }
  if (mon.proto_errors != 0) {
    std::fprintf(stderr, "FAIL [%s]: AXI4 proto_errors=%llu\n",
                 cfg.name, static_cast<unsigned long long>(mon.proto_errors));
    return st;
  }
  st.ok = true;
  return st;
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string elf_path;
  uint8_t opt_cache = 0;
  uint8_t opt_bpu   = 0;
  uint8_t opt_fast  = 0;
  bool opt_dump_console = false;
  uint64_t opt_max_cycles = 8000000;
  bool has_sig = false;
  uint64_t exp_sig[4] = {0, 0, 0, 0};

  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--elf") == 0 && i + 1 < argc) {
      elf_path = argv[++i];
    } else if (std::strcmp(argv[i], "--cache") == 0 && i + 1 < argc) {
      opt_cache = static_cast<uint8_t>(std::atoi(argv[++i]));
    } else if (std::strcmp(argv[i], "--bpu") == 0 && i + 1 < argc) {
      opt_bpu = static_cast<uint8_t>(std::atoi(argv[++i]));
    } else if (std::strcmp(argv[i], "--fast") == 0 && i + 1 < argc) {
      opt_fast = static_cast<uint8_t>(std::atoi(argv[++i]));
    } else if (std::strcmp(argv[i], "--max-cycles") == 0 && i + 1 < argc) {
      opt_max_cycles = std::strtoull(argv[++i], nullptr, 0);
    } else if (std::strcmp(argv[i], "--sig0") == 0 && i + 1 < argc) {
      exp_sig[0] = std::strtoull(argv[++i], nullptr, 0); has_sig = true;
    } else if (std::strcmp(argv[i], "--sig1") == 0 && i + 1 < argc) {
      exp_sig[1] = std::strtoull(argv[++i], nullptr, 0); has_sig = true;
    } else if (std::strcmp(argv[i], "--sig2") == 0 && i + 1 < argc) {
      exp_sig[2] = std::strtoull(argv[++i], nullptr, 0); has_sig = true;
    } else if (std::strcmp(argv[i], "--sig3") == 0 && i + 1 < argc) {
      exp_sig[3] = std::strtoull(argv[++i], nullptr, 0); has_sig = true;
    } else if (std::strcmp(argv[i], "--dump-console") == 0) {
      opt_dump_console = true;
    }
  }

  std::printf(
      "INFO [w4_chimera_mpu_axi4_top]: SKU=%s hash=0x%016llx W=%u/%u/%u "
      "ROB=%u PRF=%u LQ=%u SQ=%u LSU=%u FPU=%u VPU=%u\n",
      w4_sku_expected::kSkuName,
      static_cast<unsigned long long>(w4_sku_expected::kCfgHash64),
      w4_sku_expected::kDecodeWidth, w4_sku_expected::kRenameWidth,
      w4_sku_expected::kRetireWidth, w4_sku_expected::kRobEntries,
      w4_sku_expected::kPrfEntries, w4_sku_expected::kLqEntries,
      w4_sku_expected::kSqEntries, w4_sku_expected::kLsuUnits,
      w4_sku_expected::kFpuUnits, w4_sku_expected::kVpuLanes);

  w4_tb::FlatRam ram;

  // --- Mode A: Real RV64 ELF64 execution with frozen Spike signature check ---
  if (!elf_path.empty()) {
    ram.Reset();
    uint64_t entry = 0;
    if (!ram.LoadElf64(elf_path, &entry)) return 1;
    RunCfg cfg;
    cfg.name                = elf_path.c_str();
    cfg.cache_en            = opt_cache;
    cfg.bpu_en              = opt_bpu;
    cfg.fast_fetch_en       = opt_fast;
    cfg.stress_backpressure = false;
    cfg.max_cycles          = opt_max_cycles;
    RunStats st = RunAxi4Sim(&ram, cfg);
    if (!st.ok) return 1;

    uint64_t got_sig[4];
    for (int k = 0; k < 4; k++) {
      got_sig[k] = ram.GetWord64(w4_tb::kSigBase + 8ull * k);
    }
    if (has_sig) {
      bool sig_ok = true;
      for (int k = 0; k < 4; k++) {
        char label[32];
        std::snprintf(label, sizeof(label), "ELF_sig[%d]", k);
        sig_ok &= w4_tb::CheckEq64(label, got_sig[k], exp_sig[k]);
      }
      if (!sig_ok) return 1;
    }
    if (opt_dump_console) {
      const uint64_t clen = ram.GetWord64(0x800010F0ULL);
      const size_t n = (clen < 0x3F00ULL) ? static_cast<size_t>(clen) : 0x3F00u;
      std::string out(n, '\0');
      for (size_t k = 0; k < n; ++k) {
        const uint64_t w = ram.GetWord64((0x80001100ULL + k) & ~7ULL);
        out[k] = static_cast<char>((w >> (8u * ((0x80001100ULL + k) & 7ULL))) & 0xFFu);
      }
      std::printf("--- GUEST CONSOLE (%zu B) ---\n%s--- END CONSOLE ---\n", n, out.c_str());
    }
    std::printf(
        "PASS [AXI4 ELF %s mode=%u/%u/%u]: entry=0x%llx cycles=%llu commits=%u "
        "ipc=%.3f ar=%llu(b8=%llu) aw=%llu(b8=%llu) sig=[0x%016llx, 0x%016llx, 0x%016llx, 0x%016llx] proto_err=0\n",
        elf_path.c_str(), opt_cache, opt_bpu, opt_fast,
        static_cast<unsigned long long>(entry),
        static_cast<unsigned long long>(st.cycles), st.commits,
        st.cycles ? static_cast<double>(st.commits) / static_cast<double>(st.cycles) : 0.0,
        static_cast<unsigned long long>(st.ar_beats),
        static_cast<unsigned long long>(st.ar_burst8),
        static_cast<unsigned long long>(st.aw_beats),
        static_cast<unsigned long long>(st.aw_burst8),
        static_cast<unsigned long long>(got_sig[0]),
        static_cast<unsigned long long>(got_sig[1]),
        static_cast<unsigned long long>(got_sig[2]),
        static_cast<unsigned long long>(got_sig[3]));
    return 0;
  }

  // --- Mode B: Built-in 4-Part Product Verification Suite ---
  // 1. Full ISA + RVV 1.0 + Zacas/Zabha/Zalasr + Ztso Live Snoop Boot
  {
    w4_tb::BuildProductBootImage(&ram);
    RunCfg cfg;
    cfg.name         = "AXI4_boot_isa_ztso";
    cfg.enable_snoop = true;
    RunStats st = RunAxi4Sim(&ram, cfg);
    if (!st.ok) return 1;
    bool pass = w4_tb::VerifyGoldenResults(ram);
    if (st.vec_vlenb != 16u || st.vec_ret == 0 || st.vec_elem < 4) {
      std::fprintf(stderr, "FAIL [AXI4]: RVV 1.0 telemetry mismatch\n");
      pass = false;
    }
    if (st.lock_beats == 0) {
      std::fprintf(stderr, "FAIL [AXI4]: expected AXI4 exclusive lock beats > 0\n");
      pass = false;
    }
    if (!st.snoop0_injected || st.snoop0_replays_at != 0) {
      std::fprintf(stderr, "FAIL [AXI4]: RVWMO snoop check failed\n");
      pass = false;
    }
    if (!st.snoop1_injected || !st.saw_ztso_replay || st.ztso_replays < 1) {
      std::fprintf(stderr, "FAIL [AXI4]: Ztso live snoop check failed\n");
      pass = false;
    }
    if (!pass) return 1;
    std::printf(
        "PASS [w4_chimera_mpu_axi4_top/boot]: SKU=%s cycles=%llu commits=%u vec_ret=%u "
        "vec_elem=%u axi_ar=%llu(b8=%llu) axi_aw=%llu(b8=%llu) axi_lock=%llu ztso_replays=%u proto_err=0\n",
        w4_sku_expected::kSkuName, static_cast<unsigned long long>(st.cycles),
        st.commits, st.vec_ret, st.vec_elem,
        static_cast<unsigned long long>(st.ar_beats),
        static_cast<unsigned long long>(st.ar_burst8),
        static_cast<unsigned long long>(st.aw_beats),
        static_cast<unsigned long long>(st.aw_burst8),
        static_cast<unsigned long long>(st.lock_beats), st.ztso_replays);
  }

  // 2. Unaligned 4-offset (PC % 8 in {0,2,4,6}) + 64B Line-Straddle across all 3 FE modes
  const struct {
    const char* name;
    uint8_t c, b, f;
  } kUnalignedModes[3] = {
      {"AXI4_unaligned_0_0_0", 0, 0, 0},
      {"AXI4_unaligned_1_0_0", 1, 0, 0},
      {"AXI4_unaligned_1_1_1", 1, 1, 1},
  };
  for (const auto& m : kUnalignedModes) {
    w4_tb::BuildUnalignedFetchImage(&ram);
    RunCfg cfg;
    cfg.name          = m.name;
    cfg.cache_en      = m.c;
    cfg.bpu_en        = m.b;
    cfg.fast_fetch_en = m.f;
    RunStats st = RunAxi4Sim(&ram, cfg);
    if (!st.ok || !w4_tb::VerifyUnalignedFetchResults(ram)) return 1;
    std::printf("PASS [%s]: cycles=%llu commits=%u ar=%llu proto_err=0\n",
                m.name, static_cast<unsigned long long>(st.cycles), st.commits,
                static_cast<unsigned long long>(st.ar_beats));
  }

  // 3. Independent MEIP/SEIP + mip Read-Visibility + mideleg[9] S-Mode Delegation
  {
    w4_tb::BuildIrqRoutingImage(&ram);
    RunCfg cfg;
    cfg.name                = "AXI4_irq_meip_seip_deleg";
    cfg.enable_doorbell_irq = true;
    cfg.allow_traps         = true;
    RunStats st = RunAxi4Sim(&ram, cfg);
    if (!st.ok || !w4_tb::VerifyIrqRoutingResults(ram)) return 1;
    std::printf("PASS [AXI4_irq_meip_seip_deleg]: cycles=%llu commits=%u traps=%u proto_err=0\n",
                static_cast<unsigned long long>(st.cycles), st.commits, st.traps_seen);
  }

  // 4. Live KVM Hardware Virtualization (RV64 H-Extension: M->HS->VS->VSEIP->VM-Exit)
  {
    w4_tb::BuildKvmVirtualizationImage(&ram);
    RunCfg cfg;
    cfg.name        = "AXI4_kvm_hext_virt";
    cfg.allow_traps = true;
    RunStats st = RunAxi4Sim(&ram, cfg);
    if (!st.ok || !w4_tb::VerifyKvmVirtualizationResults(ram)) return 1;
    std::printf("PASS [AXI4_kvm_hext_virt]: cycles=%llu commits=%u traps=%u proto_err=0\n",
                static_cast<unsigned long long>(st.cycles), st.commits, st.traps_seen);
  }

  // 5. P1-CORE-03b: Exclusive Write EXOKAY (win) vs OKAY (contention fail != bus err)
  //    vs SLVERR/DECERR (bus error -> precise Store/AMO Access Fault trap) + LR/SC snoop
  {
    constexpr uint64_t kExclWinAddr     = w4_tb::kScratch + 0x80ull;
    constexpr uint64_t kExclContendAddr = w4_tb::kScratch + 0x88ull;
    constexpr uint64_t kExclSlverrAddr  = w4_tb::kScratch + 0x90ull;
    constexpr uint64_t kExclDecerrAddr  = w4_tb::kScratch + 0x98ull;
    constexpr uint64_t kExclLrscAddr    = w4_tb::kScratch + 0xC0ull;
    constexpr uint64_t kContenderVal    = 0xC07E11D055AA1234ull;
    constexpr uint64_t kTrapVec         = w4_tb::kRamBase + 0x0800ull;
    constexpr uint32_t kCrMtval         = 0x343u;
    constexpr uint32_t A5               = 15u;

    ram.Reset();
    ram.PutWord64(kExclWinAddr,     0x100ull);
    ram.PutWord64(kExclContendAddr, 0x200ull);
    ram.PutWord64(kExclSlverrAddr,  0x300ull);
    ram.PutWord64(kExclDecerrAddr,  0x400ull);
    ram.PutWord64(kExclLrscAddr,    0x500ull);

    w4_tb::MiniAsm a(w4_tb::kRamBase);
    a.Li32(w4_tb::S0, static_cast<uint32_t>(w4_tb::kFrame));
    a.Li32(w4_tb::T0, static_cast<uint32_t>(kTrapVec));
    a.Csrrw(w4_tb::X0, w4_tb::kCrMtvec, w4_tb::T0);
    a.Addi(w4_tb::S2, w4_tb::X0, 0); // trap counter

    // (1) Exclusive WIN (EXOKAY): amoadd.d +0x25 -> old=0x100, mem=0x125, 0 traps
    a.Li32(w4_tb::S1, static_cast<uint32_t>(kExclWinAddr));
    a.Addi(w4_tb::T0, w4_tb::X0, 0x25);
    a.AmoOp(0x00u, w4_tb::F3_D, 1, 1, w4_tb::A0, w4_tb::T0, w4_tb::S1);
    a.Sd(w4_tb::A0, w4_tb::S0, 0x00);

    // (2) Exclusive CONTENTION FAIL (OKAY): slave drops write & returns OKAY (NOT bus error!)
    a.Li32(w4_tb::S1, static_cast<uint32_t>(kExclContendAddr));
    a.Addi(w4_tb::T0, w4_tb::X0, 0x33);
    a.AmoOp(0x00u, w4_tb::F3_D, 1, 1, w4_tb::A1, w4_tb::T0, w4_tb::S1);
    a.Sd(w4_tb::A1, w4_tb::S0, 0x08);

    // (3) LR/SC contention fail via snoop (rd=1, RAM untouched) + uncontended LR/SC win (rd=0)
    a.Li32(w4_tb::S1, static_cast<uint32_t>(kExclLrscAddr));
    a.Emit(w4_tb::MiniAsm::Amo(0x02u, 1, 0, w4_tb::F3_D, w4_tb::T0, w4_tb::S1, 0)); // lr.d.aq
    for (int k = 0; k < 28; ++k) a.Nop(); // allow lr.d.aq to commit and snoop_inv_valid_i to arrive before sc.d
    a.Addi(w4_tb::T1, w4_tb::X0, 0x77);
    a.Emit(w4_tb::MiniAsm::Amo(0x03u, 0, 1, w4_tb::F3_D, w4_tb::A2, w4_tb::S1, w4_tb::T1)); // sc.d.rl -> fail (1)
    a.Sd(w4_tb::A2, w4_tb::S0, 0x10);
    a.Ld(w4_tb::T2, w4_tb::S1, 0);
    a.Sd(w4_tb::T2, w4_tb::S0, 0x18); // expect still 0x500
    a.Emit(w4_tb::MiniAsm::Amo(0x02u, 1, 0, w4_tb::F3_D, w4_tb::T0, w4_tb::S1, 0)); // lr.d.aq
    a.Addi(w4_tb::T1, w4_tb::X0, 0x88);
    a.Emit(w4_tb::MiniAsm::Amo(0x03u, 0, 1, w4_tb::F3_D, w4_tb::A3, w4_tb::S1, w4_tb::T1)); // sc.d.rl -> win (0)
    a.Sd(w4_tb::A3, w4_tb::S0, 0x20);

    // (4) Exclusive SLVERR bus error -> exact Store/AMO Access Fault trap (mcause=7)
    a.Li32(w4_tb::S1, static_cast<uint32_t>(kExclSlverrAddr));
    a.Addi(w4_tb::T0, w4_tb::X0, 1);
    const uint64_t slverr_pc = a.CurPc();
    a.AmoOp(0x00u, w4_tb::F3_D, 1, 1, w4_tb::A4, w4_tb::T0, w4_tb::S1);
    a.Fence();

    // (5) Exclusive DECERR bus error -> exact Store/AMO Access Fault trap (mcause=7)
    a.Li32(w4_tb::S1, static_cast<uint32_t>(kExclDecerrAddr));
    a.Addi(w4_tb::T0, w4_tb::X0, 1);
    const uint64_t decerr_pc = a.CurPc();
    a.AmoOp(0x00u, w4_tb::F3_D, 1, 1, A5, w4_tb::T0, w4_tb::S1);
    a.Fence();

    a.Sd(w4_tb::S2, w4_tb::S0, 0x28); // total traps logged
    a.Li32(w4_tb::T0, static_cast<uint32_t>(w4_tb::kToHost));
    a.Addi(w4_tb::T1, w4_tb::X0, 1);
    a.Sd(w4_tb::T1, w4_tb::T0, 0);
    a.JalSelf();
    a.LoadIntoRam(&ram);

    // Trap handler at kTrapVec: record (mcause, mtval, mepc) at kFrame + 0x100 + 32*s2, skip insn.
    w4_tb::MiniAsm tr(kTrapVec);
    tr.Csrrs(w4_tb::T3, w4_tb::kCrMcause, w4_tb::X0);
    tr.Csrrs(w4_tb::T4, kCrMtval,         w4_tb::X0);
    tr.Csrrs(w4_tb::T5, w4_tb::kCrMepc,   w4_tb::X0);
    tr.Slli(w4_tb::T6, w4_tb::S2, 5);
    tr.Add(w4_tb::T6, w4_tb::T6, w4_tb::S0);
    tr.Addi(w4_tb::T6, w4_tb::T6, 0x100);
    tr.Sd(w4_tb::T3, w4_tb::T6, 0);
    tr.Sd(w4_tb::T4, w4_tb::T6, 8);
    tr.Sd(w4_tb::T5, w4_tb::T6, 16);
    tr.Addi(w4_tb::S2, w4_tb::S2, 1);
    tr.Addi(w4_tb::T5, w4_tb::T5, 4);
    tr.Csrrw(w4_tb::X0, w4_tb::kCrMepc, w4_tb::T5);
    tr.Mret();
    tr.LoadIntoRam(&ram);

    RunCfg cfg;
    cfg.name                 = "AXI4_excl_okay_exokay_err";
    cfg.enable_excl_monitor  = true;
    cfg.excl_contend_addr    = kExclContendAddr;
    cfg.excl_contend_val     = kContenderVal;
    cfg.excl_slverr_addr     = kExclSlverrAddr;
    cfg.excl_decerr_addr     = kExclDecerrAddr;
    cfg.excl_lrsc_snoop_addr = kExclLrscAddr;
    cfg.allow_traps          = true;
    RunStats st = RunAxi4Sim(&ram, cfg);
    if (!st.ok) return 1;
    bool pass = true;
    pass &= w4_tb::CheckEq64("excl_win_old",     ram.GetWord64(w4_tb::kFrame + 0x00), 0x100ull);
    pass &= w4_tb::CheckEq64("excl_win_mem",     ram.GetWord64(kExclWinAddr),         0x125ull);
    pass &= w4_tb::CheckEq64("excl_contend_mem", ram.GetWord64(kExclContendAddr),     kContenderVal);
    pass &= w4_tb::CheckEq64("lrsc_fail_rd",     ram.GetWord64(w4_tb::kFrame + 0x10), 1ull);
    pass &= w4_tb::CheckEq64("lrsc_fail_mem",    ram.GetWord64(w4_tb::kFrame + 0x18), 0x500ull);
    pass &= w4_tb::CheckEq64("lrsc_win_rd",      ram.GetWord64(w4_tb::kFrame + 0x20), 0ull);
    pass &= w4_tb::CheckEq64("lrsc_win_mem",     ram.GetWord64(kExclLrscAddr),        0x88ull);
    pass &= w4_tb::CheckEq64("excl_slverr_mem",  ram.GetWord64(kExclSlverrAddr),      0x300ull);
    pass &= w4_tb::CheckEq64("excl_decerr_mem",  ram.GetWord64(kExclDecerrAddr),      0x400ull);
    pass &= w4_tb::CheckEq64("excl_trap_cnt",    ram.GetWord64(w4_tb::kFrame + 0x28), 2ull);
    pass &= w4_tb::CheckEq64("trap0_mcause",     ram.GetWord64(w4_tb::kFrame + 0x100), 7ull);
    pass &= w4_tb::CheckEq64("trap0_mtval",      ram.GetWord64(w4_tb::kFrame + 0x108), kExclSlverrAddr);
    pass &= w4_tb::CheckEq64("trap0_mepc",       ram.GetWord64(w4_tb::kFrame + 0x110), slverr_pc);
    pass &= w4_tb::CheckEq64("trap1_mcause",     ram.GetWord64(w4_tb::kFrame + 0x120), 7ull);
    pass &= w4_tb::CheckEq64("trap1_mtval",      ram.GetWord64(w4_tb::kFrame + 0x128), kExclDecerrAddr);
    pass &= w4_tb::CheckEq64("trap1_mepc",       ram.GetWord64(w4_tb::kFrame + 0x130), decerr_pc);
    if (st.traps_seen != 2u || !st.excl_contend_injected ||
        st.excl_wr_exok != 1u || st.excl_wr_ok_fail != 1u ||
        st.excl_wr_slverr != 1u || st.excl_wr_decerr != 1u ||
        st.excl_rsp_mismatch != 0u) {
      std::fprintf(stderr,
                   "FAIL [AXI4_excl_okay_exokay_err]: traps=%u contend=%d exok=%u ok_fail=%u slverr=%u decerr=%u mismatch=%u\n",
                   st.traps_seen, st.excl_contend_injected ? 1 : 0, st.excl_wr_exok,
                   st.excl_wr_ok_fail, st.excl_wr_slverr, st.excl_wr_decerr, st.excl_rsp_mismatch);
      pass = false;
    }
    if (!pass) return 1;
    std::printf("PASS [AXI4_excl_okay_exokay_err]: cycles=%llu exok=%u ok_fail=%u slverr=%u decerr=%u traps=%u proto_err=0\n",
                static_cast<unsigned long long>(st.cycles), st.excl_wr_exok, st.excl_wr_ok_fail,
                st.excl_wr_slverr, st.excl_wr_decerr, st.traps_seen);
  }

  std::printf("PASS [w4_chimera_mpu_axi4_top]: ALL 7 product regression subtests PASSED (SKU=%s).\n",
              w4_sku_expected::kSkuName);
  return 0;
}
