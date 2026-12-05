// ============================================================================
// tb_w24_rvv_div_and_identity.cpp -- Unified Sprint Dec 5-11 Track S1
// Verification Harness on Official `w4_chimera_mpu_axi4_top` (`W4_STD_PROD`).
//
// Modes (`--mode all|identity|rvv_div|bug_uvm_1|bug_uvm_2|bug_uvm_3|coremark_fab_dyn`):
//   1. identity         : Distinct SKU_STD_PROD (4 != 0), cfg_hash64 match,
//                         isa_string Zacas/Zabha/Zalasr/Ztso/Smnpm, live MISA
//                         H/S/U/V readback, and ENABLE_CHIMERA_VM_FETCH CSR + port.
//   2. rvv_div          : All 81 RVV 1.0 vdivu/vdiv/vremu/vrem (.vv/.vx,
//                         SEW=8/16/32/64, mf2/m1/m2/m4, masked/unmasked,
//                         vta/vma, vstart, vl=0, aliasing, div0, INT_MIN/-1)
//                         checked byte-exact against sim/tb/rvv_div_oracle.py.
//   3. bug_uvm_1        : Direct fab_dyn_i=1 dual-dest fused `c.addi a7,1` +
//                         `add a5,t5,a7` PRF-gen wraparound regression.
//   4. coremark_fab_dyn : Live CoreMark ELF with fab_dyn_i=1 cross-checked
//                         against all 4 frozen Spike signature words.
//   5. bug_uvm_2        : Direct cache_en_i=0 post-`amocas.q` FP + RVV boundary
//                         progress & golden check (both fab_dyn=0 and fab_dyn=1).
//   6. bug_uvm_3        : M-mode MRET & S-mode SRET with illegal fall-through
//                         word asserting ZERO spurious rvfi_trap_o pulses.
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
#include "tb_w4_common.h"
#include "rvv_div_vectors.h"

namespace {

constexpr uint32_t kCrVstart      = 0x008;
constexpr uint32_t kCrMisa        = 0x301;
constexpr uint32_t kCrScfgChimera = 0x5C0;
constexpr uint32_t kCrSaux6       = 0x5C1;

constexpr uint32_t A5 = 15;
constexpr uint32_t A7 = 17;

struct SimCfg {
  const char* name          = "sim";
  uint8_t  cache_en         = 1;
  uint8_t  fab_dyn          = 0;
  uint8_t  bpu_en           = 1;
  uint8_t  fast_fetch_en    = 1;
  bool     allow_traps      = false;
  bool     check_rvfi_trap  = true;
  bool     pulse_chimera_cfg = false;
  bool     stress_bp        = false;
  uint64_t max_cycles       = 400000;
};

struct SimResult {
  bool     ok                = false;
  uint64_t cycles            = 0;
  uint32_t commits           = 0;
  uint32_t vec_ret           = 0;
  uint32_t vec_elem          = 0;
  uint32_t traps_seen        = 0;
  uint32_t spurious_rvfi_traps = 0;
};

inline void EmitVle8(w4_tb::MiniAsm& a, uint32_t vd, uint32_t rs1) {
  // vle8.v vd, (rs1), vm=1 (unmasked)
  a.Emit((1u << 25) | (rs1 << 15) | (0u << 12) | (vd << 7) | 0x07u);
}

inline void EmitVse8(w4_tb::MiniAsm& a, uint32_t vs3, uint32_t rs1) {
  // vse8.v vs3, (rs1), vm=1 (unmasked)
  a.Emit((1u << 25) | (rs1 << 15) | (0u << 12) | (vs3 << 7) | 0x27u);
}

inline void EmitVdivOp(w4_tb::MiniAsm& a, uint8_t f6, uint8_t vm, uint32_t vs2,
                       uint32_t rs1_or_vs1, uint8_t is_vx, uint32_t vd) {
  const uint32_t f3 = is_vx ? 6u : 2u;  // OPMVX=110, OPMVV=010
  a.Emit((static_cast<uint32_t>(f6) << 26) |
         (static_cast<uint32_t>(vm & 1u) << 25) |
         ((vs2 & 31u) << 20) |
         ((rs1_or_vs1 & 31u) << 15) |
         (f3 << 12) |
         ((vd & 31u) << 7) |
         0x57u);
}

inline void EmitFdivD(w4_tb::MiniAsm& a, uint32_t fd, uint32_t fs1, uint32_t fs2) {
  a.Emit(w4_tb::MiniAsm::R(0x0Du, fs2, fs1, 0u, fd, 0x53u));
}

inline void EmitFsd(w4_tb::MiniAsm& a, uint32_t fs2, uint32_t rs1, int32_t imm) {
  a.Emit(w4_tb::MiniAsm::S(imm, fs2, rs1, 3u, 0x27u));
}

inline void EmitFld(w4_tb::MiniAsm& a, uint32_t fd, uint32_t rs1, int32_t imm) {
  a.Emit(w4_tb::MiniAsm::I(imm, rs1, 3u, fd, 0x07u));
}

inline void EmitFeqD(w4_tb::MiniAsm& a, uint32_t rd, uint32_t fs1, uint32_t fs2) {
  a.Emit(w4_tb::MiniAsm::R(0x51u, fs2, fs1, 2u, rd, 0x53u));
}

SimResult RunAxi4(w4_tb::FlatRam* ram, const SimCfg& cfg) {
  auto dut = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  SimResult res;

  dut->clk_i               = 0;
  dut->rst_ni              = 0;
  dut->cache_en_i          = cfg.cache_en;
  dut->fab_dyn_i           = cfg.fab_dyn;
  dut->fab_sched_mode_i    = 0;
  dut->fe_bpu_en_i         = cfg.bpu_en;
  dut->fe_fast_fetch_en_i  = cfg.fast_fetch_en;
  dut->ztso_force_en_i     = 0;
  dut->snoop_inv_valid_i   = 0;
  dut->snoop_inv_all_i     = 0;
  dut->snoop_inv_pa_i      = 0;
  dut->irq_msip_i          = 0;
  dut->irq_mtip_i          = 0;
  dut->irq_meip_i          = 0;
  dut->irq_seip_i          = 0;
  dut->mtime_i             = 0;
  dut->pg16k_en_i          = 0;
  dut->entropy_seed_i      = 0xA55Au;
  dut->chimera_cfg_valid_i = 0;
  dut->chimera_cfg_op_i    = 0;
  dut->chimera_cfg_idx_i   = 0;
  dut->chimera_cfg_subword_i = 0;
  dut->chimera_cfg_data_i  = 0;
  dut->chimera_xcmd_valid_i = 0;
  dut->chimera_xcmd_op_i   = 0;
  dut->chimera_xcmd_arg_i  = 0;
  dut->eval();

  if (!w4_tb::VerifySkuGeometry(*dut, cfg.name)) {
    return res;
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

  bool     aw_captured    = false;
  bool     w_last_seen    = false;
  uint8_t  wr_id          = 0;
  uint64_t wr_addr        = 0;
  uint8_t  wr_len         = 0;
  uint8_t  wr_lock        = 0;
  uint64_t wr_data_buf[8] = {0};
  uint8_t  wr_strb_buf[8] = {0};
  uint8_t  wr_w_cnt       = 0;
  bool     b_active       = false;
  int      b_delay        = 0;
  uint8_t  b_id           = 0;
  uint8_t  b_resp         = 0;

  uint64_t drain_after_tohost = 0;
  uint64_t cyc = 0;

  for (; cyc < cfg.max_cycles; ++cyc) {
    const bool in_reset = (cyc < 6);
    dut->rst_ni             = in_reset ? 0 : 1;
    dut->cache_en_i         = cfg.cache_en;
    dut->fab_dyn_i          = cfg.fab_dyn;
    dut->fe_bpu_en_i        = cfg.bpu_en;
    dut->fe_fast_fetch_en_i = cfg.fast_fetch_en;
    dut->mtime_i            = 0x100000000ull + cyc;

    // Exercise exposed Chimera VM fetch sideband config port cleanly on cycle 12
    if (cfg.pulse_chimera_cfg && cyc == 12) {
      dut->chimera_cfg_valid_i   = 1;
      dut->chimera_cfg_op_i      = 0;  // table write op 0
      dut->chimera_cfg_idx_i     = 1;
      dut->chimera_cfg_subword_i = 0;
      dut->chimera_cfg_data_i    = 0x0000000000000013ull;  // addi x0, x0, 0
    } else {
      dut->chimera_cfg_valid_i   = 0;
      dut->chimera_cfg_op_i      = 0;
      dut->chimera_cfg_idx_i     = 0;
      dut->chimera_cfg_subword_i = 0;
      dut->chimera_cfg_data_i    = 0;
    }

    const bool allow_ar = !cfg.stress_bp || ((cyc % 5) != 0);
    const bool allow_aw = !cfg.stress_bp || ((cyc % 3) != 0);
    const bool allow_w  = !cfg.stress_bp || ((cyc % 4) != 0);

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

    dut->m_axi_bvalid_i = (!in_reset && b_active && (b_delay == 0)) ? 1 : 0;
    dut->m_axi_bid_i    = b_id;
    dut->m_axi_bresp_i  = b_resp;

    dut->eval();

    if (!in_reset) {
      if (cfg.check_rvfi_trap && (dut->rvfi_trap_o != 0u) && !dut->trap_valid_o) {
        ++res.spurious_rvfi_traps;
        if (res.spurious_rvfi_traps <= 4u) {
          std::fprintf(stderr,
                       "FAIL [%s]: BUG-UVM-3 SPURIOUS rvfi_trap_o=0x%x with trap_valid_o=0 at cyc=%llu pc=0x%llx\n",
                       cfg.name, static_cast<unsigned>(dut->rvfi_trap_o),
                       static_cast<unsigned long long>(cyc),
                       static_cast<unsigned long long>(dut->arch_pc_o));
        }
      }
      if (dut->trap_valid_o) {
        ++res.traps_seen;
        if (!cfg.allow_traps) {
          std::fprintf(stderr,
                       "FAIL [%s]: UNEXPECTED TRAP at cyc=%llu cause=0x%llx tval=0x%llx epc=0x%llx\n",
                       cfg.name, static_cast<unsigned long long>(cyc),
                       static_cast<unsigned long long>(dut->trap_cause_o),
                       static_cast<unsigned long long>(dut->trap_tval_o),
                       static_cast<unsigned long long>(dut->trap_epc_o));
          return res;
        }
      }

      if (!rd_q.empty()) {
        if (rd_q.front().delay > 0) {
          --rd_q.front().delay;
        } else if (dut->m_axi_rvalid_i && dut->m_axi_rready_o) {
          if (rd_q.front().beat == rd_q.front().len) {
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
        r.delay = cfg.stress_bp ? 1 : 0;
        rd_q.push_back(r);
      }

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
        wr_len      = dut->m_axi_awlen_o;
        wr_lock     = dut->m_axi_awlock_o;
      }
      if (!w_last_seen && !b_active && dut->m_axi_wvalid_o && dut->m_axi_wready_i) {
        if (wr_w_cnt < 8u) {
          wr_data_buf[wr_w_cnt] = dut->m_axi_wdata_o;
          wr_strb_buf[wr_w_cnt] = dut->m_axi_wstrb_o;
          ++wr_w_cnt;
        }
        if (dut->m_axi_wlast_o) {
          w_last_seen = true;
        }
      }
      if (aw_captured && w_last_seen && !b_active) {
        bool ok_w = true;
        for (uint8_t b = 0; b < wr_w_cnt; ++b) {
          ok_w &= ram->Write64Strobe(wr_addr + static_cast<uint64_t>(b) * 8ull,
                                     wr_data_buf[b], wr_strb_buf[b]);
        }
        b_active    = true;
        b_delay     = cfg.stress_bp ? 1 : 0;
        b_id        = wr_id;
        b_resp      = ok_w ? (wr_lock ? 1 : 0) : 2;
        aw_captured = false;
        w_last_seen = false;
        wr_w_cnt    = 0;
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

  res.cycles   = cyc;
  res.commits  = dut->commit_ctr_o;
  res.vec_ret  = dut->vec_retire_ctr_o;
  res.vec_elem = dut->vec_elem_ctr_o;

  if (!ram->tohost_written() || ram->tohost_val() != 1) {
    std::fprintf(stderr,
                 "FAIL [%s]: tohost=%d val=0x%llx after %llu cycles (commit=%u pc=0x%llx)\n",
                 cfg.name, ram->tohost_written() ? 1 : 0,
                 static_cast<unsigned long long>(ram->tohost_val()),
                 static_cast<unsigned long long>(cyc),
                 dut->commit_ctr_o,
                 static_cast<unsigned long long>(dut->arch_pc_o));
    return res;
  }
  if (cfg.check_rvfi_trap && res.spurious_rvfi_traps != 0u) {
    std::fprintf(stderr, "FAIL [%s]: saw %u spurious rvfi_trap_o pulses\n",
                 cfg.name, res.spurious_rvfi_traps);
    return res;
  }
  res.ok = true;
  return res;
}

// ============================================================================
// Suite 1: Product Identity & Official AXI4 Entry Truthfulness
// ============================================================================
bool RunIdentitySuite() {
  using namespace w4_tb;

  // Static manifest/RTL wire identity & ISA string truthfulness checks
  auto dut_chk = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  dut_chk->clk_i = 0;
  dut_chk->rst_ni = 0;
  dut_chk->eval();

  bool ok = true;
  if (!VerifySkuGeometry(*dut_chk, "identity")) ok = false;

  if (dut_chk->product_sku_o != 4u || dut_chk->product_sku_o == 0u) {
    std::fprintf(stderr,
                 "FAIL [identity]: product_sku_o=%u (expected distinct SKU_STD_PROD=4 != 0)\n",
                 static_cast<unsigned>(dut_chk->product_sku_o));
    ok = false;
  }
  if (dut_chk->product_cfg_hash_o != w4_sku_expected::kHwCfgHash64) {
    std::fprintf(stderr,
                 "FAIL [identity]: product_cfg_hash_o=0x%016llx != manifest kHwCfgHash64=0x%016llx\n",
                 static_cast<unsigned long long>(dut_chk->product_cfg_hash_o),
                 static_cast<unsigned long long>(w4_sku_expected::kHwCfgHash64));
    ok = false;
  }
  if (dut_chk->cfg_hash_match_o != 1u) {
    std::fprintf(stderr, "FAIL [identity]: cfg_hash_match_o=%u != 1\n",
                 static_cast<unsigned>(dut_chk->cfg_hash_match_o));
    ok = false;
  }

  const std::string isa(w4_sku_expected::kIsaString);
  const char* req_exts[] = {"zacas", "zabha", "zalasr", "ztso", "smnpm"};
  for (const char* ext : req_exts) {
    if (isa.find(ext) == std::string::npos) {
      std::fprintf(stderr, "FAIL [identity]: kIsaString '%s' missing '%s'\n",
                   isa.c_str(), ext);
      ok = false;
    }
  }
  if (w4_sku_expected::kEnableChimeraVmFetch != 1u ||
      w4_sku_expected::kEnablePg16k != 1u ||
      w4_sku_expected::kPmmPmlen16En != 1u) {
    std::fprintf(stderr,
                 "FAIL [identity]: PROD flags mismatch (vm_fetch=%u pg16k=%u pmlen16=%u)\n",
                 w4_sku_expected::kEnableChimeraVmFetch,
                 w4_sku_expected::kEnablePg16k,
                 w4_sku_expected::kPmmPmlen16En);
    ok = false;
  }

  // Live MISA + Chimera v2.5 CSR + Chimera VM-fetch port test on AXI4 top
  FlatRam ram;
  ram.Reset();
  MiniAsm a(kRamBase);
  a.Li32(S1, static_cast<uint32_t>(kFrame));

  // Read live MISA CSR (0x301) -> Frame[0]
  a.Csrrs(T0, kCrMisa, X0);
  a.Sd(T0, S1, 0x00);

  // Exercise Wave 22 / Chimera v2.5 CSRs (0x5C0 scfg_chimera, 0x5C1 saux6)
  a.Li32(T1, 0x055u);
  a.Csrrw(X0, kCrScfgChimera, T1);
  a.Csrrs(T2, kCrScfgChimera, X0);
  a.Sd(T2, S1, 0x08);

  a.Li32(T3, 0x2Au);
  a.Csrrw(X0, kCrSaux6, T3);
  a.Csrrs(T4, kCrSaux6, X0);
  a.Sd(T4, S1, 0x10);

  // Clear scfg_chimera back to 0 cleanly
  a.Csrrw(X0, kCrScfgChimera, X0);

  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name              = "identity";
  cfg.pulse_chimera_cfg = true;
  cfg.max_cycles        = 50000;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  const uint64_t misa_got = ram.GetWord64(kFrame + 0x00);
  const uint64_t scfg_got = ram.GetWord64(kFrame + 0x08);
  const uint64_t saux_got = ram.GetWord64(kFrame + 0x10);

  const uint64_t misa_exp = w4_sku_expected::kMisaReset;
  if (misa_got != misa_exp) {
    std::fprintf(stderr, "FAIL [identity]: live misa=0x%016llx != expected 0x%016llx\n",
                 static_cast<unsigned long long>(misa_got),
                 static_cast<unsigned long long>(misa_exp));
    ok = false;
  }
  // Explicitly verify MXL=2, H=bit7, S=bit18, U=bit20, V=bit21
  const bool has_h = ((misa_got >> 7) & 1ull) != 0;
  const bool has_s = ((misa_got >> 18) & 1ull) != 0;
  const bool has_u = ((misa_got >> 20) & 1ull) != 0;
  const bool has_v = ((misa_got >> 21) & 1ull) != 0;
  if (!(has_h && has_s && has_u && has_v && ((misa_got >> 62) == 2ull))) {
    std::fprintf(stderr, "FAIL [identity]: MISA privilege/vector bits incomplete: 0x%016llx\n",
                 static_cast<unsigned long long>(misa_got));
    ok = false;
  }
  if (scfg_got != 0x055ull) {
    std::fprintf(stderr, "FAIL [identity]: scfg_chimera readback=0x%llx != 0x55\n",
                 static_cast<unsigned long long>(scfg_got));
    ok = false;
  }
  if (saux_got != 0x2Aull) {
    std::fprintf(stderr, "FAIL [identity]: saux6 readback=0x%016llx != 0x2A\n",
                 static_cast<unsigned long long>(saux_got));
    ok = false;
  }

  if (ok) {
    std::printf("PASS [identity]: SKU=%u (W4_STD_PROD) hw_cfg_hash=0x%016llx misa=0x%016llx (H=%d S=%d U=%d V=%d) chimera_vm_fetch=1 cycles=%llu\n",
                static_cast<unsigned>(dut_chk->product_sku_o),
                static_cast<unsigned long long>(dut_chk->product_cfg_hash_o),
                static_cast<unsigned long long>(misa_got),
                has_h ? 1 : 0, has_s ? 1 : 0, has_u ? 1 : 0, has_v ? 1 : 0,
                static_cast<unsigned long long>(r.cycles));
  }
  return ok;
}

// ============================================================================
// Suite 2: Comprehensive RVV 1.0 Integer Vector Div/Rem Oracle Regression
// ============================================================================
bool RunRvvDivSuite() {
  using namespace w4_tb;

  constexpr uint64_t kDataBase = 0x80020000ull;
  constexpr uint64_t kOutBase  = 0x80040000ull;
  constexpr uint64_t kInStride  = 256ull;  // v0[16] @+0, vs2[64] @+16, vs1[64] @+80, vd_init[64] @+144
  constexpr uint64_t kOutStride = 80ull;   // vd_out[64] @+0, vstart_after[8] @+64

  FlatRam ram;
  ram.Reset();

  // Populate all oracle inputs into RAM
  for (size_t idx = 0; idx < kNumRvvDivCases; ++idx) {
    const RvvDivCase& c = kRvvDivCases[idx];
    const uint64_t base = kDataBase + idx * kInStride;
    for (int i = 0; i < 16; ++i) ram.PutByte(base + 0 + i, c.v0[i]);
    for (int i = 0; i < 64; ++i) ram.PutByte(base + 16 + i, c.vs2[i]);
    for (int i = 0; i < 64; ++i) ram.PutByte(base + 80 + i, c.vs1[i]);
    for (int i = 0; i < 64; ++i) ram.PutByte(base + 144 + i, c.vd_init[i]);
  }

  MiniAsm a(kRamBase);
  // Enable mstatus.VS (bit 9) and mstatus.FS (bit 13)
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);

  for (size_t idx = 0; idx < kNumRvvDivCases; ++idx) {
    const RvvDivCase& c = kRvvDivCases[idx];
    const uint64_t in_base  = kDataBase + idx * kInStride;
    const uint64_t out_base = kOutBase + idx * kOutStride;

    uint32_t vs2 = 4u, vs1 = 12u, vd = 8u;
    if (c.alias_mode == 1u) {
      vd = 4u;
    } else if (c.alias_mode == 2u) {
      vd = 12u;
    } else if (c.alias_mode == 3u) {
      vs1 = 4u;
      vd  = 4u;
    }

    const uint32_t load_lmul = (c.nregs == 1u) ? 0u : ((c.nregs == 2u) ? 1u : 2u);
    const uint32_t load_nbytes = static_cast<uint32_t>(c.nregs) * 16u;

    // 1. Load v0 mask register (16 bytes, e8m1)
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0u);  // e8, m1, tu, mu
    a.Li32(A0, static_cast<uint32_t>(in_base + 0));
    EmitVle8(a, 0u, A0);

    // 2. Load vs2, vs1, vd_init using e8, m1/m2/m4
    a.Li32(T0, load_nbytes);
    a.Vsetvli(T3, T0, load_lmul);
    if (c.alias_mode == 0u) {
      a.Li32(A0, static_cast<uint32_t>(in_base + 144));
      EmitVle8(a, vd, A0);
    }
    a.Li32(A0, static_cast<uint32_t>(in_base + 16));
    EmitVle8(a, vs2, A0);
    if (c.alias_mode != 3u) {
      a.Li32(A0, static_cast<uint32_t>(in_base + 80));
      EmitVle8(a, vs1, A0);
    }

    // 3. Load scalar operand for .vx
    if (c.is_vx) {
      a.Li64(T2, c.scalar_val, T6);
    }

    // 4. Configure target vtype + vl + vstart
    const uint32_t vtypei = (static_cast<uint32_t>(c.vma) << 7) |
                            (static_cast<uint32_t>(c.vta) << 6) |
                            (static_cast<uint32_t>(c.sew_enc) << 3) |
                            static_cast<uint32_t>(c.lmul_enc);
    a.Li32(T0, c.vl);
    a.Vsetvli(T3, T0, vtypei);
    a.Li32(T0, c.vstart);
    a.Csrrw(X0, kCrVstart, T0);

    // 5. Execute the RVV 1.0 integer div/rem instruction
    EmitVdivOp(a, c.funct6, c.vm, vs2, c.is_vx ? T2 : vs1, c.is_vx, vd);

    // 6. Capture vstart immediately after execution (must be reset to 0!)
    a.Csrrs(T4, kCrVstart, X0);
    a.Li32(A1, static_cast<uint32_t>(out_base));
    a.Sd(T4, A1, 64);

    // 7. Store full destination register group (nregs * 16 bytes) for byte-exact check
    a.Li32(T0, load_nbytes);
    a.Vsetvli(T3, T0, load_lmul);
    EmitVse8(a, vd, A1);
  }

  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name       = "rvv_div";
  cfg.cache_en   = 1;
  cfg.fab_dyn    = 1;
  cfg.bpu_en     = 1;
  cfg.fast_fetch_en = 1;
  cfg.max_cycles = 1000000;

  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  size_t passed = 0;
  size_t failed = 0;
  for (size_t idx = 0; idx < kNumRvvDivCases; ++idx) {
    const RvvDivCase& c = kRvvDivCases[idx];
    const uint64_t out_base = kOutBase + idx * kOutStride;
    const size_t nbytes = static_cast<size_t>(c.nregs) * 16u;

    bool case_ok = true;
    const uint64_t vstart_after = ram.GetWord64(out_base + 64);
    if (vstart_after != 0ull) {
      std::fprintf(stderr, "FAIL [rvv_div/%s]: vstart_after=%llu != 0\n",
                   c.name, static_cast<unsigned long long>(vstart_after));
      case_ok = false;
    }
    for (size_t b = 0; b < nbytes; ++b) {
      const uint64_t w64 = ram.GetWord64(out_base + (b & ~7ull));
      const uint8_t got = static_cast<uint8_t>((w64 >> ((b & 7u) * 8u)) & 0xFFu);
      if (got != c.expected[b]) {
        if (case_ok) {
          std::fprintf(stderr,
                       "FAIL [rvv_div/%s]: byte[%zu] got=0x%02x expected=0x%02x (sew=%u lmul=%u vl=%u vstart=%u vm=%u vma=%u vta=%u)\n",
                       c.name, b, got, c.expected[b],
                       8u << c.sew_enc, c.lmul_enc, c.vl, c.vstart, c.vm, c.vma, c.vta);
        }
        case_ok = false;
      }
    }
    if (case_ok) {
      ++passed;
    } else {
      ++failed;
    }
  }

  if (failed != 0u) {
    std::fprintf(stderr, "FAIL [rvv_div]: %zu/%zu cases passed, %zu FAILED\n",
                 passed, kNumRvvDivCases, failed);
    return false;
  }
  std::printf("PASS [rvv_div]: %zu/%zu RVV 1.0 div/rem oracle cases EXACT MATCH (cycles=%llu commits=%u vec_ret=%u vec_elem=%u)\n",
              passed, kNumRvvDivCases,
              static_cast<unsigned long long>(r.cycles),
              r.commits, r.vec_ret, r.vec_elem);
  return true;
}

// ============================================================================
// Suite 3: BUG-UVM-1 Direct Dual-Dest Fusion + PRF-Gen Wraparound (`fab_dyn=1`)
// ============================================================================
bool RunBugUvm1DirectSuite() {
  using namespace w4_tb;

  constexpr uint64_t kIters = 512ull;
  FlatRam ram;
  ram.Reset();

  MiniAsm a(kRamBase);
  a.Li32(S1, static_cast<uint32_t>(kFrame));
  a.Li32(A0, static_cast<uint32_t>(kScratch));
  a.Li32(T5, 0x12340000u);  // base constant
  a.Addi(A7, X0, 0);        // loop counter updated by fused c.addi a7, 1
  a.Addi(S0, X0, 0);        // accumulator of a5
  a.Li32(T1, static_cast<uint32_t>(kIters));

  // Align loop body to 4-byte boundary so c.addi a7,1 (2B) + add a5,t5,a7 (4B)
  // triggers the exact dual-dest CoreMark fusion pattern.
  if ((a.CurPc() & 2ull) != 0ull) a.CNop();
  const uint64_t loop_pc = a.CurPc();
  // Exact CoreMark dual-dest fused pair:
  a.Emit16(0x0885u);                   // c.addi a7, 1  (x17 += 1)
  a.Add(A5, T5, A7);                   // add a5, t5, a7
  a.CNop();                            // re-align to 4B
  a.Add(S0, S0, A5);                   // accumulate a5
  a.Sd(A5, A0, 0);                     // non-dest store to separate cluster traffic
  // Extra ALU traffic to force rapid PRF generation wrap-around across clusters
  a.Addi(T2, A7, 3);
  a.Addi(T3, T2, 5);
  a.Add(T4, T3, T2);
  a.Sd(T4, A0, 8);
  const int32_t br_off = static_cast<int32_t>(loop_pc - a.CurPc());
  a.Bne(A7, T1, br_off);

  a.Sd(A7, S1, 0x00);
  a.Sd(S0, S1, 0x08);
  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name          = "bug_uvm_1_direct";
  cfg.cache_en      = 1;
  cfg.fab_dyn       = 1;
  cfg.bpu_en        = 1;
  cfg.fast_fetch_en = 1;
  cfg.max_cycles    = 100000;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  // Golden: for k=1..kIters, a5 = 0x12340000 + k -> sum = kIters*0x12340000 + kIters*(kIters+1)/2
  const uint64_t exp_a7 = kIters;
  const uint64_t exp_s0 = kIters * 0x12340000ull + (kIters * (kIters + 1ull)) / 2ull;
  const uint64_t got_a7 = ram.GetWord64(kFrame + 0x00);
  const uint64_t got_s0 = ram.GetWord64(kFrame + 0x08);
  if (got_a7 != exp_a7 || got_s0 != exp_s0) {
    std::fprintf(stderr,
                 "FAIL [bug_uvm_1_direct]: a7=0x%llx (exp 0x%llx) sum=0x%llx (exp 0x%llx)\n",
                 static_cast<unsigned long long>(got_a7),
                 static_cast<unsigned long long>(exp_a7),
                 static_cast<unsigned long long>(got_s0),
                 static_cast<unsigned long long>(exp_s0));
    return false;
  }
  std::printf("PASS [bug_uvm_1_direct]: fab_dyn=1 512x fused c.addi+add a7=0x%llx sum=0x%llx (cycles=%llu commits=%u)\n",
              static_cast<unsigned long long>(got_a7),
              static_cast<unsigned long long>(got_s0),
              static_cast<unsigned long long>(r.cycles), r.commits);
  return true;
}

// ============================================================================
// Suite 4: BUG-UVM-1 Live CoreMark ELF with `fab_dyn_i=1`
// ============================================================================
bool RunCoreMarkFabDynSuite(const std::string& elf_path) {
  using namespace w4_tb;

  FlatRam ram;
  ram.Reset();
  if (!ram.LoadElf64(elf_path)) {
    return false;
  }

  SimCfg cfg;
  cfg.name          = "coremark_fab_dyn";
  cfg.cache_en      = 1;
  cfg.fab_dyn       = 1;
  cfg.bpu_en        = 1;
  cfg.fast_fetch_en = 1;
  cfg.max_cycles    = 800000;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  const uint64_t exp_sig[4] = {
      0x434f524500000000ull,
      0xe9f5e7141fd78e3aull,
      0x0000e71400000001ull,
      0x434f52454d41524bull,
  };
  bool ok = true;
  for (int i = 0; i < 4; ++i) {
    const uint64_t got = ram.GetWord64(kSigBase + static_cast<uint64_t>(i) * 8ull);
    if (got != exp_sig[i]) {
      std::fprintf(stderr, "FAIL [coremark_fab_dyn]: sig[%d]=0x%016llx != Spike 0x%016llx\n",
                   i, static_cast<unsigned long long>(got),
                   static_cast<unsigned long long>(exp_sig[i]));
      ok = false;
    }
  }
  if (ok) {
    std::printf("PASS [coremark_fab_dyn]: fab_dyn=1 Spike 256b signature EXACT MATCH (cycles=%llu commits=%u IPC=%.3f)\n",
                static_cast<unsigned long long>(r.cycles), r.commits,
                r.cycles ? static_cast<double>(r.commits) / static_cast<double>(r.cycles) : 0.0);
  }
  return ok;
}

// ============================================================================
// Suite 5: BUG-UVM-2 `cache_en_i=0` Post-`amocas.q` FP/Vector Boundary
// ============================================================================
bool RunBugUvm2Suite(uint8_t fab_dyn) {
  using namespace w4_tb;

  FlatRam ram;
  ram.Reset();
  // 16-byte aligned target for amocas.q at kScratch + 0x00
  ram.PutWord64(kScratch + 0x00, 0x1111222233334444ull);
  ram.PutWord64(kScratch + 0x08, 0x5555666677778888ull);
  // Vector inputs at kVecSrcA / kVecSrcB
  ram.PutWord32(kVecSrcA + 0,  100u);
  ram.PutWord32(kVecSrcA + 4,  200u);
  ram.PutWord32(kVecSrcA + 8,  300u);
  ram.PutWord32(kVecSrcA + 12, 400u);
  ram.PutWord32(kVecSrcB + 0,   7u);
  ram.PutWord32(kVecSrcB + 4,  11u);
  ram.PutWord32(kVecSrcB + 8,  13u);
  ram.PutWord32(kVecSrcB + 12, 17u);

  MiniAsm a(kRamBase);
  a.Li32(S1, static_cast<uint32_t>(kFrame));
  a.Li32(T0, 0x2200u);  // enable FS + VS
  a.Csrrs(X0, kCrMstatus, T0);

  // Set up FP operands: F0 = 21.0 (0x4035000000000000), F1 = 3.0 (0x4008000000000000) -> 21/3 = 7.0 (0x401C000000000000)
  a.Li64(T3, 0x4035000000000000ull, T6);
  a.FmvDX(F0, T3);
  a.Li64(T3, 0x4008000000000000ull, T6);
  a.FmvDX(F1, T3);

  a.Li32(S2, 0u);  // loop iter 0..15
  a.Li32(T4, 16u);
  const uint64_t loop_pc = a.CurPc();

  // Base pointer in x5 (T0) shared by amocas.q AND immediate post-amocas.q fsd/fld!
  a.Li32(T0, static_cast<uint32_t>(kScratch));
  // Expected pair in (A0=x10, A1=x11), desired pair in (A2=x12, A3=x13)
  a.Ld(A0, T0, 0);
  a.Ld(A1, T0, 8);
  a.Addi(A2, A0, 1);
  a.Addi(A3, A1, 2);
  // 128-bit amocas.q (f3=4, even rd=A0=10, even rs2=A2=12, rs1=T0=5)
  a.Amocas(4u, 1u, 1u, A0, A2, T0);
  // Immediately follow with FP divide + fsd/fld sharing T0 (exact BUG-UVM-2 deadlock site!)
  EmitFdivD(a, F2, F0, F1);       // F2 = 7.0
  EmitFsd(a, F2, T0, 0x40);       // fsd f2, 0x40(x5)
  EmitFld(a, F3, T0, 0x40);       // fld f3, 0x40(x5)
  EmitFeqD(a, T1, F2, F3);        // T1 = 1
  a.FmvXD(T2, F3);                // T2 = 0x401C000000000000

  // Follow with RVV load + vdivu.vv + store in uncached mode
  a.Li32(T3, 4u);
  a.Vsetvli(X0, T3, 0x10u);       // e32, m1, tu, mu
  a.Li32(A4, static_cast<uint32_t>(kVecSrcA));
  a.Vle32(V1, A4);
  a.Li32(A4, static_cast<uint32_t>(kVecSrcB));
  a.Vle32(V2, A4);
  EmitVdivOp(a, 0x20u, 1u, V1, V2, 0u, V3);  // vdivu.vv v3, v1, v2
  a.Li32(A4, static_cast<uint32_t>(kFrame + 0x20));
  a.Vse32(V3, A4);

  a.Addi(S2, S2, 1);
  const int32_t br_off = static_cast<int32_t>(loop_pc - a.CurPc());
  a.Bne(S2, T4, br_off);

  // Store final results to Frame
  a.Li32(T0, static_cast<uint32_t>(kScratch));
  a.Ld(A0, T0, 0);
  a.Ld(A1, T0, 8);
  a.Sd(A0, S1, 0x00);
  a.Sd(A1, S1, 0x08);
  a.Sd(T1, S1, 0x10);
  a.Sd(T2, S1, 0x18);

  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name          = fab_dyn ? "bug_uvm_2_uncached_fab1" : "bug_uvm_2_uncached_fab0";
  cfg.cache_en      = 0;
  cfg.fab_dyn       = fab_dyn;
  cfg.bpu_en        = 1;
  cfg.fast_fetch_en = 1;
  cfg.stress_bp     = true;
  cfg.max_cycles    = 200000;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  bool ok = true;
  ok &= CheckEq64("uvm2_cas_lo",  ram.GetWord64(kFrame + 0x00), 0x1111222233334444ull + 16ull);
  ok &= CheckEq64("uvm2_cas_hi",  ram.GetWord64(kFrame + 0x08), 0x5555666677778888ull + 32ull);
  ok &= CheckEq64("uvm2_feq",     ram.GetWord64(kFrame + 0x10), 1ull);
  ok &= CheckEq64("uvm2_fdiv",    ram.GetWord64(kFrame + 0x18), 0x401C000000000000ull);
  // 100/7=14, 200/11=18, 300/13=23, 400/17=23
  ok &= CheckEq64("uvm2_vdiv_01", ram.GetWord64(kFrame + 0x20), (18ull << 32) | 14ull);
  ok &= CheckEq64("uvm2_vdiv_23", ram.GetWord64(kFrame + 0x28), (23ull << 32) | 23ull);

  if (ok) {
    std::printf("PASS [%s]: cache_en=0 16x amocas.q->fdiv.d->fsd/fld->vdivu.vv ZERO stall (cycles=%llu commits=%u)\n",
                cfg.name, static_cast<unsigned long long>(r.cycles), r.commits);
  }
  return ok;
}

// ============================================================================
// Suite 6: BUG-UVM-3 MRET & SRET RVFI Trap Cleanliness
// ============================================================================
bool RunBugUvm3Suite(uint8_t cache_en) {
  using namespace w4_tb;

  constexpr uint64_t kMTrapVec = kRamBase + 0x0400ull;
  constexpr uint64_t kSTrapVec = kRamBase + 0x0600ull;
  constexpr uint64_t kSEntry   = kRamBase + 0x0800ull;
  constexpr uint32_t kLoops    = 8u;

  FlatRam ram;
  ram.Reset();

  // M-mode boot (0x8000_0000)
  {
    MiniAsm m(kRamBase);
    m.Li32(S1, static_cast<uint32_t>(kFrame));
    m.Li32(T0, static_cast<uint32_t>(kMTrapVec));
    m.Csrrw(X0, kCrMtvec, T0);
    // Open PMP for S-mode over full 2 MiB RAM
    m.Li32(T0, 0x0Fu);
    m.Csrrw(X0, kCrPmpcfg0, T0);
    m.Li32(T0, static_cast<uint32_t>((kRamBase + kRamSize) >> 2));
    m.Csrrw(X0, kCrPmpaddr0, T0);
    // Delegate S-mode ecall (cause 9) to S-mode; keep M-mode ecall (cause 11) in M-mode
    m.Li32(T0, (1u << 9));
    m.Csrrw(X0, kCrMedeleg, T0);
    m.Csrrw(X0, kCrMideleg, X0);
    m.Csrrw(X0, kCrMie, X0);

    // 8x M-mode ecall -> M-trap handler -> MRET (with 0x00000000 shadow after MRET!)
    m.Addi(S0, X0, 0);
    m.Li32(T4, kLoops);
    const uint64_t m_loop = m.CurPc();
    m.Ecall();
    m.Addi(S0, S0, 1);
    m.Bne(S0, T4, static_cast<int32_t>(m_loop - m.CurPc()));
    m.Sd(S0, S1, 0x00);  // Frame[0] = 8

    // MRET into S-mode (MPP=01 -> 0x800), with illegal 0x00000000 right after MRET!
    m.Li32(T0, 0x800u);
    m.Csrrw(X0, kCrMstatus, T0);
    m.Li32(T0, static_cast<uint32_t>(kSEntry));
    m.Csrrw(X0, kCrMepc, T0);
    m.Mret();
    m.Emit(0x00000000u);  // Illegal fall-through shadow behind MRET!
    m.Emit(0x00000000u);
    m.LoadIntoRam(&ram, false);
  }

  // M-mode trap handler (0x8000_0400)
  {
    MiniAsm mt(kMTrapVec);
    mt.Csrrs(T0, kCrMepc, X0);
    mt.Addi(T0, T0, 4);
    mt.Csrrw(X0, kCrMepc, T0);
    mt.Mret();
    mt.Emit(0x00000000u);  // Illegal fall-through shadow behind MRET!
    mt.Emit(0x00000000u);
    mt.LoadIntoRam(&ram, false);
  }

  // S-mode trap handler (0x8000_0600)
  {
    MiniAsm st(kSTrapVec);
    st.Csrrs(T0, kCrSepc, X0);
    st.Addi(T0, T0, 4);
    st.Csrrw(X0, kCrSepc, T0);
    st.Sret();
    st.Emit(0x00000000u);  // Illegal fall-through shadow behind SRET!
    st.Emit(0x00000000u);
    st.LoadIntoRam(&ram, false);
  }

  // S-mode body (0x8000_0800)
  {
    MiniAsm s(kSEntry);
    s.Li32(T0, static_cast<uint32_t>(kSTrapVec));
    s.Csrrw(X0, kCrStvec, T0);
    s.Addi(S2, X0, 0);
    s.Li32(T4, kLoops);
    const uint64_t s_loop = s.CurPc();
    s.Ecall();  // delegated cause 9 -> S-trap handler -> SRET
    s.Addi(S2, S2, 1);
    s.Bne(S2, T4, static_cast<int32_t>(s_loop - s.CurPc()));
    s.Sd(S2, S1, 0x08);  // Frame[1] = 8
    s.Fence();
    s.FenceI();
    s.Li32(T0, static_cast<uint32_t>(kToHost));
    s.Addi(T1, X0, 1);
    s.Sd(T1, T0, 0);
    s.Fence();
    s.FenceI();
    s.JalSelf();
    s.LoadIntoRam(&ram, false);
  }

  SimCfg cfg;
  cfg.name            = cache_en ? "bug_uvm_3_mret_sret_c1" : "bug_uvm_3_mret_sret_c0";
  cfg.cache_en        = cache_en;
  cfg.fab_dyn         = 1;
  cfg.bpu_en          = 1;
  cfg.fast_fetch_en   = 1;
  cfg.allow_traps     = true;
  cfg.check_rvfi_trap = true;
  cfg.max_cycles      = 100000;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  bool ok = true;
  ok &= CheckEq64("uvm3_m_ecalls", ram.GetWord64(kFrame + 0x00), kLoops);
  ok &= CheckEq64("uvm3_s_ecalls", ram.GetWord64(kFrame + 0x08), kLoops);
  if (r.traps_seen != kLoops * 2u) {
    std::fprintf(stderr, "FAIL [%s]: traps_seen=%u != expected %u\n",
                 cfg.name, r.traps_seen, kLoops * 2u);
    ok = false;
  }
  if (ok) {
    std::printf("PASS [%s]: %u MRET/SRET trap returns with 0x00000000 shadows -> ZERO spurious rvfi_trap_o pulses (cycles=%llu)\n",
                cfg.name, r.traps_seen, static_cast<unsigned long long>(r.cycles));
  }
  return ok;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  std::string mode = "all";
  std::string coremark_elf = "tests/benchmarks/elf/coremark_perf_rva23.elf";

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--mode") == 0 && i + 1 < argc) {
      mode = argv[++i];
    } else if (std::strcmp(argv[i], "--coremark-elf") == 0 && i + 1 < argc) {
      coremark_elf = argv[++i];
    } else {
      std::fprintf(stderr, "Usage: %s [--mode all|identity|rvv_div|bug_uvm_1|coremark_fab_dyn|bug_uvm_2|bug_uvm_3] [--coremark-elf <path>]\n", argv[0]);
      return 2;
    }
  }

  bool all_ok = true;
  if (mode == "all" || mode == "identity") {
    all_ok &= RunIdentitySuite();
  }
  if (mode == "all" || mode == "rvv_div") {
    all_ok &= RunRvvDivSuite();
  }
  if (mode == "all" || mode == "bug_uvm_1") {
    all_ok &= RunBugUvm1DirectSuite();
  }
  if (mode == "all" || mode == "coremark_fab_dyn") {
    all_ok &= RunCoreMarkFabDynSuite(coremark_elf);
  }
  if (mode == "all" || mode == "bug_uvm_2") {
    all_ok &= RunBugUvm2Suite(0);
    all_ok &= RunBugUvm2Suite(1);
  }
  if (mode == "all" || mode == "bug_uvm_3") {
    all_ok &= RunBugUvm3Suite(1);
    all_ok &= RunBugUvm3Suite(0);
  }

  if (!all_ok) {
    std::fprintf(stderr, "OVERALL FAIL [tb_w24_rvv_div_and_identity mode=%s]\n", mode.c_str());
    return 1;
  }
  std::printf("OVERALL PASS [tb_w24_rvv_div_and_identity mode=%s]\n", mode.c_str());
  return 0;
}
