// ============================================================================
// tb_w4_wishbone.cpp -- Live Verilator Product Regression for
// `w4_chimera_mpu_wishbone_top` (64-bit Wishbone B4 Pipelined Master + Live
// `mosaic_ztso_snoop`).
//
// Runs ALL 5 product subtests back-to-back:
//   1. Elaborated SKU geometry lock check against `w4_sku_expected.h`
//   2. Full RV64GC + RVA23 + RVV 1.0 + Zacas/Zabha/Zalasr/Ztso snoop boot
//   3. 4-offset unaligned fetch (PC % 8 in {0,2,4,6} & PC % 64 == 62) across
//      all 3 frontend switch profiles: (0/0/0), (1/0/0), and (1/1/1)
//   4. Independent MEIP/SEIP + mip read-visibility + mideleg[9] S-mode trap
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>

#include "Vw4_chimera_mpu_wishbone_top.h"
#include "tb_w4_common.h"

namespace {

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

struct RunCfg {
  const char* name = "run";
  uint8_t cache_en = 0;
  uint8_t bpu_en = 0;
  uint8_t fast_fetch_en = 0;
  bool enable_snoop = false;
  bool enable_doorbell_irq = false;
  bool allow_traps = false;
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
  uint64_t txns = 0;
  uint64_t lock_txns = 0;
  uint64_t proto_errors = 0;
  uint32_t traps_seen = 0;
};

RunStats RunWbSim(w4_tb::FlatRam* ram, const RunCfg& cfg) {
  auto dut = std::make_unique<Vw4_chimera_mpu_wishbone_top>();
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

  bool     wb_active = false;
  int      wb_delay  = 0;
  uint64_t wb_rdata  = 0;
  bool     wb_err    = false;

  bool     pending_snoop      = false;
  uint64_t pending_snoop_pa   = 0;
  uint64_t drain_after_tohost = 0;
  uint8_t  irq_meip_drv       = 0;
  uint8_t  irq_seip_drv       = 0;

  WbMonitor mon;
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
    }

    pending_snoop = false;

    if (!in_reset) {
      if (wb_active) {
        if (wb_delay > 0) {
          --wb_delay;
        } else {
          wb_active = false;
        }
      }
      if (!wb_active && dut->wb_cyc_o && dut->wb_stb_o && !dut->wb_stall_i) {
        wb_active = true;
        wb_delay  = 1;
        if (dut->wb_we_o) {
          const bool ok_w = ram->Write64Strobe(dut->wb_adr_o, dut->wb_dat_o, dut->wb_sel_o);
          wb_rdata = 0;
          wb_err   = !ok_w;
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
        } else {
          bool fault = false;
          wb_rdata = ram->Read64Aligned(dut->wb_adr_o, &fault);
          wb_err   = fault;

          if (cfg.enable_snoop) {
            const uint64_t line = dut->wb_adr_o & ~63ull;
            if (!st.snoop0_injected && (line == w4_tb::kSnoopLine0)) {
              st.snoop0_injected   = true;
              pending_snoop        = true;
              pending_snoop_pa     = w4_tb::kSnoopLine0;
              wb_delay             = 3;
              st.snoop0_replays_at = dut->ztso_replay_ctr_o;
            } else if (!st.snoop1_injected && (line == w4_tb::kSnoopLine1) && dut->ztso_en_o) {
              st.snoop1_injected = true;
              pending_snoop      = true;
              pending_snoop_pa   = w4_tb::kSnoopLine1;
              wb_delay           = 3;
            }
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
  st.txns         = mon.txns;
  st.lock_txns    = mon.lock_txns;
  st.proto_errors = mon.proto_errors;

  if (!ram->tohost_written() || ram->tohost_val() != 1) {
    std::fprintf(stderr,
                 "FAIL [%s]: tohost=%d val=0x%llx after %llu cycles (commit=%u pc=0x%llx)\n",
                 cfg.name, ram->tohost_written() ? 1 : 0,
                 static_cast<unsigned long long>(ram->tohost_val()),
                 static_cast<unsigned long long>(cyc), dut->commit_ctr_o,
                 static_cast<unsigned long long>(dut->arch_pc_o));
    return st;
  }
  if (mon.proto_errors != 0) {
    std::fprintf(stderr, "FAIL [%s]: Wishbone proto_errors=%llu\n",
                 cfg.name, static_cast<unsigned long long>(mon.proto_errors));
    return st;
  }
  st.ok = true;
  return st;
}

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::printf(
      "INFO [w4_chimera_mpu_wishbone_top]: SKU=%s hash=0x%016llx W=%u/%u/%u "
      "ROB=%u PRF=%u LQ=%u SQ=%u LSU=%u FPU=%u VPU=%u\n",
      w4_sku_expected::kSkuName,
      static_cast<unsigned long long>(w4_sku_expected::kCfgHash64),
      w4_sku_expected::kDecodeWidth, w4_sku_expected::kRenameWidth,
      w4_sku_expected::kRetireWidth, w4_sku_expected::kRobEntries,
      w4_sku_expected::kPrfEntries, w4_sku_expected::kLqEntries,
      w4_sku_expected::kSqEntries, w4_sku_expected::kLsuUnits,
      w4_sku_expected::kFpuUnits, w4_sku_expected::kVpuLanes);

  w4_tb::FlatRam ram;

  // 1. Full ISA + RVV 1.0 + Zacas/Zabha/Zalasr + Ztso Live Snoop Boot
  {
    w4_tb::BuildProductBootImage(&ram);
    RunCfg cfg;
    cfg.name         = "WB_boot_isa_ztso";
    cfg.enable_snoop = true;
    RunStats st = RunWbSim(&ram, cfg);
    if (!st.ok) return 1;
    bool pass = w4_tb::VerifyGoldenResults(ram);
    if (st.vec_vlenb != 16u || st.vec_ret == 0 || st.vec_elem < 4) {
      std::fprintf(stderr, "FAIL [Wishbone]: RVV 1.0 telemetry mismatch\n");
      pass = false;
    }
    if (st.lock_txns == 0) {
      std::fprintf(stderr, "FAIL [Wishbone]: expected WB lock_txns > 0\n");
      pass = false;
    }
    if (!st.snoop0_injected || st.snoop0_replays_at != 0) {
      std::fprintf(stderr, "FAIL [Wishbone]: RVWMO snoop check failed\n");
      pass = false;
    }
    if (!st.snoop1_injected || !st.saw_ztso_replay || st.ztso_replays < 1) {
      std::fprintf(stderr, "FAIL [Wishbone]: Ztso live snoop check failed\n");
      pass = false;
    }
    if (!pass) return 1;
    std::printf(
        "PASS [w4_chimera_mpu_wishbone_top/boot]: SKU=%s cycles=%llu commits=%u vec_ret=%u "
        "vec_elem=%u wb_txns=%llu wb_lock=%llu ztso_replays=%u proto_err=0\n",
        w4_sku_expected::kSkuName, static_cast<unsigned long long>(st.cycles),
        st.commits, st.vec_ret, st.vec_elem,
        static_cast<unsigned long long>(st.txns),
        static_cast<unsigned long long>(st.lock_txns), st.ztso_replays);
  }

  // 2. Unaligned 4-offset (PC % 8 in {0,2,4,6}) + 64B Line-Straddle across all 3 FE modes
  const struct {
    const char* name;
    uint8_t c, b, f;
  } kUnalignedModes[3] = {
      {"WB_unaligned_0_0_0", 0, 0, 0},
      {"WB_unaligned_1_0_0", 1, 0, 0},
      {"WB_unaligned_1_1_1", 1, 1, 1},
  };
  for (const auto& m : kUnalignedModes) {
    w4_tb::BuildUnalignedFetchImage(&ram);
    RunCfg cfg;
    cfg.name          = m.name;
    cfg.cache_en      = m.c;
    cfg.bpu_en        = m.b;
    cfg.fast_fetch_en = m.f;
    RunStats st = RunWbSim(&ram, cfg);
    if (!st.ok || !w4_tb::VerifyUnalignedFetchResults(ram)) return 1;
    std::printf("PASS [%s]: cycles=%llu commits=%u txns=%llu proto_err=0\n",
                m.name, static_cast<unsigned long long>(st.cycles), st.commits,
                static_cast<unsigned long long>(st.txns));
  }

  // 3. Independent MEIP/SEIP + mip Read-Visibility + mideleg[9] S-Mode Delegation
  {
    w4_tb::BuildIrqRoutingImage(&ram);
    RunCfg cfg;
    cfg.name                = "WB_irq_meip_seip_deleg";
    cfg.enable_doorbell_irq = true;
    cfg.allow_traps         = true;
    RunStats st = RunWbSim(&ram, cfg);
    if (!st.ok || !w4_tb::VerifyIrqRoutingResults(ram)) return 1;
    std::printf("PASS [WB_irq_meip_seip_deleg]: cycles=%llu commits=%u traps=%u proto_err=0\n",
                static_cast<unsigned long long>(st.cycles), st.commits, st.traps_seen);
  }

  std::printf("PASS [w4_chimera_mpu_wishbone_top]: ALL 5 product regression subtests PASSED (SKU=%s).\n",
              w4_sku_expected::kSkuName);
  return 0;
}
