// ============================================================================
// tb_w24_rvv_viota_vid.cpp -- Independent RVV 1.0 `viota.m` & `vid.v`
// Verification Harness on Official `w4_chimera_mpu_axi4_top` (`W4_STD_PROD`).
//
// Modes (`--mode all|functional|traps`):
//   1. functional : Astra's dual-check ({0,1,2} vs {0,2,3} at active {0,2,3}),
//                   ALL 22 legal (SEW={8,16,32,64} x LMUL={mf8..m8}) combos,
//                   vl={0,1,mid,VLMAX} up to VLMAX=128 (e8/m8), vma={0,1},
//                   vta={0,1} (strict undisturbed + spec-allowed agnostic),
//                   register-group boundaries up to v31, and vid.v vstart
//                   resume + vstart clear-on-commit, checked against
//                   sim/tb/rvv_viota_vid_oracle.py.
//   2. traps      : All 17 mandatory illegal-instruction traps with live M-mode
//                   trap handler verifying mcause==2, exact mepc, vstart
//                   untouched, and zero VRF destination clobber.
// ============================================================================

#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_axi4_top.h"
#include "tb_w4_common.h"
#include "rvv_viota_vid_vectors.h"

namespace {

constexpr uint32_t kCrVstart  = 0x008;
constexpr uint32_t kCrMtvec   = 0x305;
constexpr uint32_t kCrMepc    = 0x341;
constexpr uint32_t kCrMcause  = 0x342;
constexpr uint32_t S3         = 19u;

struct SimCfg {
  const char* name       = "sim";
  uint8_t  cache_en      = 1;
  uint8_t  fab_dyn       = 1;
  uint8_t  bpu_en        = 1;
  uint8_t  fast_fetch_en = 1;
  bool     allow_traps   = false;
  uint64_t max_cycles    = 2000000;
};

struct SimResult {
  bool     ok         = false;
  uint64_t cycles     = 0;
  uint32_t commits    = 0;
  uint32_t vec_ret    = 0;
  uint32_t vec_elem   = 0;
  uint32_t traps_seen = 0;
};

inline void EmitVle8(w4_tb::MiniAsm& a, uint32_t vd, uint32_t rs1) {
  a.Emit((1u << 25) | (rs1 << 15) | (0u << 12) | (vd << 7) | 0x07u);
}

inline void EmitVse8(w4_tb::MiniAsm& a, uint32_t vs3, uint32_t rs1) {
  a.Emit((1u << 25) | (rs1 << 15) | (0u << 12) | (vs3 << 7) | 0x27u);
}

inline void EmitViotaM(w4_tb::MiniAsm& a, uint32_t vd, uint32_t vs2, uint32_t vm) {
  // OPMVV (f3=010), funct6=010100 (0x14), rs1=10000 (16)
  a.Emit((0x14u << 26) | ((vm & 1u) << 25) | ((vs2 & 31u) << 20) |
         (16u << 15) | (2u << 12) | ((vd & 31u) << 7) | 0x57u);
}

inline void EmitVidV(w4_tb::MiniAsm& a, uint32_t vd, uint32_t vs2, uint32_t vm) {
  // OPMVV (f3=010), funct6=010100 (0x14), rs1=10001 (17); legal requires vs2==0
  a.Emit((0x14u << 26) | ((vm & 1u) << 25) | ((vs2 & 31u) << 20) |
         (17u << 15) | (2u << 12) | ((vd & 31u) << 7) | 0x57u);
}

inline uint32_t LmulEncForNregs(uint32_t nregs) {
  if (nregs == 1u) return 0u;
  if (nregs == 2u) return 1u;
  if (nregs == 4u) return 2u;
  return 3u;  // 8 regs -> m8
}

inline uint64_t ReadElemLE(const uint8_t* buf, size_t idx, size_t sew_bytes) {
  uint64_t v = 0;
  for (size_t k = 0; k < sew_bytes; ++k) {
    v |= static_cast<uint64_t>(buf[idx * sew_bytes + k]) << (8u * k);
  }
  return v;
}

SimResult RunAxi4(w4_tb::FlatRam* ram, const SimCfg& cfg) {
  auto dut = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  SimResult res;

  dut->clk_i                 = 0;
  dut->rst_ni                = 0;
  dut->cache_en_i            = cfg.cache_en;
  dut->fab_dyn_i             = cfg.fab_dyn;
  dut->fab_sched_mode_i      = 0;
  dut->fe_bpu_en_i           = cfg.bpu_en;
  dut->fe_fast_fetch_en_i    = cfg.fast_fetch_en;
  dut->ztso_force_en_i       = 0;
  dut->snoop_inv_valid_i     = 0;
  dut->snoop_inv_all_i       = 0;
  dut->snoop_inv_pa_i        = 0;
  dut->irq_msip_i            = 0;
  dut->irq_mtip_i            = 0;
  dut->irq_meip_i            = 0;
  dut->irq_seip_i            = 0;
  dut->mtime_i               = 0;
  dut->pg16k_en_i            = 0;
  dut->entropy_seed_i        = 0xA55Au;
  dut->chimera_cfg_valid_i   = 0;
  dut->chimera_cfg_op_i      = 0;
  dut->chimera_cfg_idx_i     = 0;
  dut->chimera_cfg_subword_i = 0;
  dut->chimera_cfg_data_i    = 0;
  dut->chimera_xcmd_valid_i  = 0;
  dut->chimera_xcmd_op_i     = 0;
  dut->chimera_xcmd_arg_i    = 0;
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

    dut->m_axi_arready_i = (!in_reset && (rd_q.size() < 4u)) ? 1 : 0;
    dut->m_axi_awready_i = (!in_reset && !aw_captured && !b_active) ? 1 : 0;
    dut->m_axi_wready_i  = (!in_reset && !w_last_seen && (wr_w_cnt < 8u) && !b_active) ? 1 : 0;

    if (!in_reset && !rd_q.empty() && rd_q.front().delay <= 0) {
      const AxiRdTxn& cur = rd_q.front();
      bool fault = false;
      const uint64_t beat_addr = cur.addr + static_cast<uint64_t>(cur.beat) * 8ull;
      const uint64_t data = ram->Read64Aligned(beat_addr, &fault);
      dut->m_axi_rvalid_i = 1;
      dut->m_axi_rid_i    = cur.id;
      dut->m_axi_rdata_i  = data;
      dut->m_axi_rresp_i  = fault ? 2u : (cur.lock ? 1u : 0u);
      dut->m_axi_rlast_i  = (cur.beat == cur.len) ? 1 : 0;
    } else {
      dut->m_axi_rvalid_i = 0;
      dut->m_axi_rid_i    = 0;
      dut->m_axi_rdata_i  = 0;
      dut->m_axi_rresp_i  = 0;
      dut->m_axi_rlast_i  = 0;
    }

    if (!in_reset && b_active && b_delay <= 0) {
      dut->m_axi_bvalid_i = 1;
      dut->m_axi_bid_i    = b_id;
      dut->m_axi_bresp_i  = b_resp;
    } else {
      dut->m_axi_bvalid_i = 0;
      dut->m_axi_bid_i    = 0;
      dut->m_axi_bresp_i  = 0;
    }

    dut->clk_i = 0;
    dut->eval();

    const bool ar_hs = !in_reset && dut->m_axi_arvalid_o && dut->m_axi_arready_i;
    const uint8_t ar_id   = dut->m_axi_arid_o;
    const uint64_t ar_ad  = dut->m_axi_araddr_o;
    const uint8_t ar_len  = dut->m_axi_arlen_o;
    const uint8_t ar_lock = dut->m_axi_arlock_o;

    const bool aw_hs = !in_reset && dut->m_axi_awvalid_o && dut->m_axi_awready_i;
    const uint8_t aw_id   = dut->m_axi_awid_o;
    const uint64_t aw_ad  = dut->m_axi_awaddr_o;
    const uint8_t aw_len  = dut->m_axi_awlen_o;
    const uint8_t aw_lock = dut->m_axi_awlock_o;

    const bool w_hs   = !in_reset && dut->m_axi_wvalid_o && dut->m_axi_wready_i;
    const uint64_t wd = dut->m_axi_wdata_o;
    const uint8_t ws  = dut->m_axi_wstrb_o;
    const bool wlast  = dut->m_axi_wlast_o != 0;

    const bool r_hs = !in_reset && dut->m_axi_rvalid_i && dut->m_axi_rready_o;
    const bool b_hs = !in_reset && dut->m_axi_bvalid_i && dut->m_axi_bready_o;

    dut->clk_i = 1;
    dut->eval();

    if (!in_reset) {
      for (auto& t : rd_q) {
        if (t.delay > 0) --t.delay;
      }
      if (b_active && b_delay > 0) --b_delay;

      if (r_hs) {
        if (rd_q.front().beat == rd_q.front().len) {
          rd_q.pop_front();
        } else {
          ++rd_q.front().beat;
        }
      }
      if (b_hs) b_active = false;
      if (ar_hs) {
        AxiRdTxn t;
        t.id    = ar_id;
        t.addr  = ar_ad;
        t.len   = ar_len;
        t.beat  = 0;
        t.lock  = ar_lock;
        t.delay = 1;
        rd_q.push_back(t);
      }
      if (aw_hs) {
        aw_captured = true;
        wr_id       = aw_id;
        wr_addr     = aw_ad;
        wr_len      = aw_len;
        wr_lock     = aw_lock;
      }
      if (w_hs) {
        wr_data_buf[wr_w_cnt] = wd;
        wr_strb_buf[wr_w_cnt] = ws;
        ++wr_w_cnt;
        if (wlast) w_last_seen = true;
      }
      if (aw_captured && w_last_seen) {
        bool any_fault = false;
        const uint8_t beats = static_cast<uint8_t>(wr_len + 1u);
        for (uint8_t i = 0; i < beats && i < wr_w_cnt; ++i) {
          if (!ram->Write64Strobe(wr_addr + static_cast<uint64_t>(i) * 8ull,
                                  wr_data_buf[i], wr_strb_buf[i])) {
            any_fault = true;
          }
        }
        b_active    = true;
        b_delay     = 1;
        b_id        = wr_id;
        b_resp      = any_fault ? 2u : (wr_lock ? 1u : 0u);
        aw_captured = false;
        w_last_seen = false;
        wr_w_cnt    = 0;
      }

      if (dut->rvfi_trap_o) {
        ++res.traps_seen;
        if (!cfg.allow_traps) {
          std::fprintf(stderr, "FAIL [%s]: unexpected rvfi_trap_o at cycle %llu\n",
                       cfg.name, static_cast<unsigned long long>(cyc));
          return res;
        }
      }
      if (ram->tohost_written()) {
        if (drain_after_tohost == 0) drain_after_tohost = cyc + 128;
        if (cyc >= drain_after_tohost && rd_q.empty() && !b_active && !aw_captured) {
          break;
        }
      }
    }
  }

  res.cycles   = cyc;
  res.commits  = dut->commit_ctr_o;
  res.vec_ret  = dut->vec_retire_ctr_o;
  res.vec_elem = dut->vec_elem_ctr_o;
  if (!ram->tohost_written() || ram->tohost_val() != 1ull) {
    std::fprintf(stderr, "FAIL [%s]: tohost_written=%d val=0x%llx cycles=%llu commits=%u\n",
                 cfg.name, ram->tohost_written() ? 1 : 0,
                 static_cast<unsigned long long>(ram->tohost_val()),
                 static_cast<unsigned long long>(cyc), res.commits);
    return res;
  }
  res.ok = true;
  return res;
}

// ============================================================================
// Suite 1: Comprehensive RVV 1.0 viota.m & vid.v Functional Oracle Suite
// ============================================================================
bool RunFunctionalSuite() {
  using namespace w4_tb;

  constexpr uint64_t kDataBase  = 0x80020000ull;
  constexpr uint64_t kOutBase   = 0x80060000ull;
  constexpr uint64_t kInStride  = 256ull;  // v0[16] @+0, vs2[16] @+16, vd_init[128] @+32
  constexpr uint64_t kOutStride = 160ull;  // vd_out[128] @+0, vstart_after[8] @+128

  FlatRam ram;
  ram.Reset();

  for (size_t idx = 0; idx < kNumRvvViotaVidCases; ++idx) {
    const RvvViotaVidCase& c = kRvvViotaVidCases[idx];
    const uint64_t base = kDataBase + idx * kInStride;
    for (int i = 0; i < 16; ++i) ram.PutByte(base + 0 + i, c.v0[i]);
    for (int i = 0; i < 16; ++i) ram.PutByte(base + 16 + i, c.vs2_data[i]);
    for (int i = 0; i < 128; ++i) ram.PutByte(base + 32 + i, c.vd_init[i]);
  }

  MiniAsm a(kRamBase);
  // Enable mstatus.VS (bit 9) and mstatus.FS (bit 13)
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);

  for (size_t idx = 0; idx < kNumRvvViotaVidCases; ++idx) {
    const RvvViotaVidCase& c = kRvvViotaVidCases[idx];
    const uint64_t in_base  = kDataBase + idx * kInStride;
    const uint64_t out_base = kOutBase + idx * kOutStride;
    const uint32_t load_lmul   = LmulEncForNregs(c.nregs);
    const uint32_t load_nbytes = static_cast<uint32_t>(c.nregs) * 16u;

    // 1. Load source mask register vs2 (16 bytes, e8m1) if viota.m and vs2 != 0
    if (!c.is_vid && c.vs2 != 0u) {
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0u);  // e8, m1
      a.Li32(A0, static_cast<uint32_t>(in_base + 16));
      EmitVle8(a, c.vs2, A0);
    }

    // 2. Load v0 mask register (16 bytes, e8m1) whenever vd != 0
    if (c.vd != 0u) {
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0u);  // e8, m1
      a.Li32(A0, static_cast<uint32_t>(in_base + 0));
      EmitVle8(a, 0u, A0);
    }

    // 3. Load destination sentinel vd_init (nregs * 16 bytes)
    a.Li32(T0, load_nbytes);
    a.Vsetvli(T3, T0, load_lmul);
    a.Li32(A0, static_cast<uint32_t>(in_base + 32));
    EmitVle8(a, c.vd, A0);

    // 4. Configure target vtype + vl + vstart
    const uint32_t vtypei = (static_cast<uint32_t>(c.vma) << 7) |
                            (static_cast<uint32_t>(c.vta) << 6) |
                            (static_cast<uint32_t>(c.sew_enc) << 3) |
                            static_cast<uint32_t>(c.lmul_enc);
    a.Li32(T0, c.vl);
    a.Vsetvli(T3, T0, vtypei);
    a.Li32(T0, c.vstart);
    a.Csrrw(X0, kCrVstart, T0);

    // 5. Execute viota.m or vid.v
    if (c.is_vid) {
      EmitVidV(a, c.vd, c.vs2, c.vm);
    } else {
      EmitViotaM(a, c.vd, c.vs2, c.vm);
    }

    // 6. Read vstart immediately after commit (MUST be 0!)
    a.Csrrs(T4, kCrVstart, X0);
    a.Li32(A1, static_cast<uint32_t>(out_base));
    a.Sd(T4, A1, 128);

    // 7. Store full destination register group (nregs * 16 bytes)
    a.Li32(T0, load_nbytes);
    a.Vsetvli(T3, T0, load_lmul);
    EmitVse8(a, c.vd, A1);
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
  cfg.name       = "rvv_viota_vid_func";
  cfg.allow_traps = false;
  cfg.max_cycles = 4000000;

  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  size_t passed = 0;
  size_t failed = 0;
  size_t astra_dual_checked = 0;

  for (size_t idx = 0; idx < kNumRvvViotaVidCases; ++idx) {
    const RvvViotaVidCase& c = kRvvViotaVidCases[idx];
    const uint64_t out_base = kOutBase + idx * kOutStride;
    const size_t sew_bytes = 1u << c.sew_enc;
    const size_t nbytes = static_cast<size_t>(c.nregs) * 16u;
    const size_t nelems = nbytes / sew_bytes;
    const uint64_t all_ones = (sew_bytes == 8u) ? ~0ull : ((1ull << (8u * sew_bytes)) - 1ull);

    uint8_t got_buf[128] = {0};
    for (size_t b = 0; b < nbytes; ++b) {
      const uint64_t w64 = ram.GetWord64(out_base + (b & ~7ull));
      got_buf[b] = static_cast<uint8_t>((w64 >> ((b & 7u) * 8u)) & 0xFFu);
    }

    bool case_ok = true;
    const uint64_t vstart_after = ram.GetWord64(out_base + 128);
    if (vstart_after != 0ull) {
      std::fprintf(stderr, "FAIL [viota_vid/%s]: vstart_after=%llu != 0\n",
                   c.name, static_cast<unsigned long long>(vstart_after));
      case_ok = false;
    }

    for (size_t e = 0; e < nelems; ++e) {
      const uint64_t got = ReadElemLE(got_buf, e, sew_bytes);
      const uint64_t exp = ReadElemLE(c.expected, e, sew_bytes);
      const uint64_t old = ReadElemLE(c.vd_init, e, sew_bytes);
      const bool is_agn  = (c.agnostic[e * sew_bytes] != 0u);
      if (is_agn) {
        if (got != old && got != all_ones) {
          if (case_ok) {
            std::fprintf(stderr,
                         "FAIL [viota_vid/%s]: agnostic elem[%zu] got=0x%llx (allowed old=0x%llx or all1=0x%llx)\n",
                         c.name, e,
                         static_cast<unsigned long long>(got),
                         static_cast<unsigned long long>(old),
                         static_cast<unsigned long long>(all_ones));
          }
          case_ok = false;
        }
      } else if (got != exp) {
        if (case_ok) {
          std::fprintf(stderr,
                       "FAIL [viota_vid/%s]: elem[%zu] got=0x%llx expected=0x%llx "
                       "(op=%s sew=%u lmul=%u vl=%u vstart=%u vm=%u vma=%u vta=%u)\n",
                       c.name, e,
                       static_cast<unsigned long long>(got),
                       static_cast<unsigned long long>(exp),
                       c.is_vid ? "vid.v" : "viota.m",
                       8u << c.sew_enc, c.lmul_enc, c.vl, c.vstart, c.vm, c.vma, c.vta);
        }
        case_ok = false;
      }
    }

    // Explicit direct check for Astra's dual-check cases:
    // vs2 all-1s, v0 enables {0,2,3} -> viota.m={0,1,2}, vid.v={0,2,3} at {0,2,3}
    if (std::strncmp(c.name, "astra_dual_", 11) == 0) {
      const uint64_t e0 = ReadElemLE(got_buf, 0, sew_bytes);
      const uint64_t e2 = ReadElemLE(got_buf, 2, sew_bytes);
      const uint64_t e3 = ReadElemLE(got_buf, 3, sew_bytes);
      const uint64_t want0 = 0ull;
      const uint64_t want2 = c.is_vid ? 2ull : 1ull;
      const uint64_t want3 = c.is_vid ? 3ull : 2ull;
      if (e0 != want0 || e2 != want2 || e3 != want3) {
        std::fprintf(stderr,
                     "FAIL [astra_dual/%s]: active {0,2,3} got {%llu,%llu,%llu} expected {%llu,%llu,%llu}\n",
                     c.name,
                     static_cast<unsigned long long>(e0),
                     static_cast<unsigned long long>(e2),
                     static_cast<unsigned long long>(e3),
                     static_cast<unsigned long long>(want0),
                     static_cast<unsigned long long>(want2),
                     static_cast<unsigned long long>(want3));
        case_ok = false;
      } else {
        ++astra_dual_checked;
      }
    }

    if (case_ok) ++passed;
    else ++failed;
  }

  if (failed != 0u) {
    std::fprintf(stderr, "FAIL [rvv_viota_vid_func]: %zu/%zu cases passed, %zu FAILED\n",
                 passed, kNumRvvViotaVidCases, failed);
    return false;
  }
  std::printf("PASS [rvv_viota_vid_func]: %zu/%zu RVV 1.0 viota.m/vid.v oracle cases EXACT MATCH "
              "(astra_dual=%zu/32, all 22 legal SEWxLMUL, cycles=%llu commits=%u vec_ret=%u vec_elem=%u)\n",
              passed, kNumRvvViotaVidCases, astra_dual_checked,
              static_cast<unsigned long long>(r.cycles),
              r.commits, r.vec_ret, r.vec_elem);
  return true;
}

// ============================================================================
// Suite 2: Mandatory RVV 1.0 Illegal-Instruction Trap Suite (17/17 traps)
// ============================================================================
bool RunTrapSuite() {
  using namespace w4_tb;

  constexpr uint64_t kTrapHandlerPc = 0x80010000ull;
  constexpr uint64_t kInBase        = 0x80020000ull;
  constexpr uint64_t kTrapMetaBase  = 0x80040000ull;  // 32B per case: mcause, mepc, vstart, cnt
  constexpr uint64_t kTrapVdOutBase = 0x80050000ull;  // 128B per case

  FlatRam ram;
  ram.Reset();

  // Populate unique sentinel bytes per trap case
  std::vector<uint8_t> sentinels(kNumRvvViotaVidTrapCases * 128u, 0);
  for (size_t idx = 0; idx < kNumRvvViotaVidTrapCases; ++idx) {
    const uint64_t in_base = kInBase + idx * 256ull;
    for (int i = 0; i < 16; ++i) {
      ram.PutByte(in_base + i, 0xFFu);         // v0
      ram.PutByte(in_base + 16 + i, 0xA5u);    // vs2
    }
    for (int i = 0; i < 128; ++i) {
      const uint8_t b = static_cast<uint8_t>((0x33u + idx * 11u + i * 5u) & 0xFFu);
      sentinels[idx * 128u + i] = b;
      ram.PutByte(in_base + 32 + i, b);
    }
  }

  // Build M-mode trap handler at kTrapHandlerPc:
  //   S2 = current trap metadata pointer, S3 = trap count for current test
  MiniAsm h(kTrapHandlerPc);
  h.Csrrs(T5, kCrMcause, X0);
  h.Sd(T5, S2, 0);
  h.Csrrs(T5, kCrMepc, X0);
  h.Sd(T5, S2, 8);
  h.Csrrs(T6, kCrVstart, X0);
  h.Sd(T6, S2, 16);
  h.Addi(S3, S3, 1);
  h.Sd(S3, S2, 24);
  h.Addi(T5, T5, 4);  // skip the 32-bit trapping instruction
  h.Csrrw(X0, kCrMepc, T5);
  h.Mret();
  h.LoadIntoRam(&ram, false);

  std::vector<uint64_t> expected_mepc(kNumRvvViotaVidTrapCases, 0);

  MiniAsm a(kRamBase);
  // Enable mstatus.VS (bit 9) and mstatus.FS (bit 13)
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);
  // Install mtvec = kTrapHandlerPc (Direct mode)
  a.Li32(T0, static_cast<uint32_t>(kTrapHandlerPc));
  a.Csrrw(X0, kCrMtvec, T0);

  for (size_t idx = 0; idx < kNumRvvViotaVidTrapCases; ++idx) {
    const RvvViotaVidTrapCase& tc = kRvvViotaVidTrapCases[idx];
    const uint64_t in_base   = kInBase + idx * 256ull;
    const uint64_t meta_base = kTrapMetaBase + idx * 32ull;
    const uint64_t vd_out    = kTrapVdOutBase + idx * 128ull;

    const uint32_t load_lmul   = LmulEncForNregs(tc.nregs_check);
    const uint32_t load_nbytes = static_cast<uint32_t>(tc.nregs_check) * 16u;
    const uint32_t vd_aligned  = static_cast<uint32_t>(tc.vd) & ~(static_cast<uint32_t>(tc.nregs_check) - 1u);

    // Clear vstart before setup loads
    a.Csrrw(X0, kCrVstart, X0);

    // Load v0 and vs2 if distinct from aligned vd group
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0u);  // e8, m1
    if (vd_aligned != 0u) {
      a.Li32(A0, static_cast<uint32_t>(in_base + 0));
      EmitVle8(a, 0u, A0);
    }
    if (!tc.is_vid && (tc.vs2 < vd_aligned || tc.vs2 >= vd_aligned + tc.nregs_check) && tc.vs2 != 0u) {
      a.Li32(A0, static_cast<uint32_t>(in_base + 16));
      EmitVle8(a, tc.vs2, A0);
    }

    // Load sentinel bytes into aligned vd group
    a.Li32(T0, load_nbytes);
    a.Vsetvli(T3, T0, load_lmul);
    a.Li32(A0, static_cast<uint32_t>(in_base + 32));
    EmitVle8(a, vd_aligned, A0);

    // Point S2 at metadata slot and zero S3 + slot
    a.Li32(S2, static_cast<uint32_t>(meta_base));
    a.Addi(S3, X0, 0);
    a.Sd(X0, S2, 0);
    a.Sd(X0, S2, 8);
    a.Sd(X0, S2, 16);
    a.Sd(X0, S2, 24);

    // Configure target vtype + vl (or unsupported vtype to force vill=1!)
    const uint32_t vtypei = (static_cast<uint32_t>(tc.sew_enc) << 3) |
                            static_cast<uint32_t>(tc.lmul_enc);
    a.Li32(T0, tc.vl);
    a.Vsetvli(T3, T0, vtypei);

    // Set vstart
    a.Li32(T0, tc.vstart);
    a.Csrrw(X0, kCrVstart, T0);

    // Record exact PC of the illegal instruction and emit it!
    expected_mepc[idx] = a.CurPc();
    if (tc.is_vid) {
      EmitVidV(a, tc.vd, tc.vs2, tc.vm);
    } else {
      EmitViotaM(a, tc.vd, tc.vs2, tc.vm);
    }

    // MRET lands here: reset vstart=0 and store aligned vd group to check zero clobber!
    a.Csrrw(X0, kCrVstart, X0);
    a.Li32(T0, load_nbytes);
    a.Vsetvli(T3, T0, load_lmul);
    a.Li32(A1, static_cast<uint32_t>(vd_out));
    EmitVse8(a, vd_aligned, A1);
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
  cfg.name        = "rvv_viota_vid_traps";
  cfg.allow_traps = true;
  cfg.max_cycles  = 1000000;

  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  size_t passed = 0;
  size_t failed = 0;

  for (size_t idx = 0; idx < kNumRvvViotaVidTrapCases; ++idx) {
    const RvvViotaVidTrapCase& tc = kRvvViotaVidTrapCases[idx];
    const uint64_t meta_base = kTrapMetaBase + idx * 32ull;
    const uint64_t vd_out    = kTrapVdOutBase + idx * 128ull;
    const size_t nbytes      = static_cast<size_t>(tc.nregs_check) * 16u;

    const uint64_t mcause   = ram.GetWord64(meta_base + 0);
    const uint64_t mepc     = ram.GetWord64(meta_base + 8);
    const uint64_t vstart_h = ram.GetWord64(meta_base + 16);
    const uint64_t trap_cnt = ram.GetWord64(meta_base + 24);

    bool ok = true;
    if (trap_cnt != 1ull) {
      std::fprintf(stderr, "FAIL [trap/%s]: trap_cnt=%llu != 1 (illegal instruction NOT trapped!)\n",
                   tc.name, static_cast<unsigned long long>(trap_cnt));
      ok = false;
    }
    if (mcause != 2ull) {
      std::fprintf(stderr, "FAIL [trap/%s]: mcause=%llu != 2 (EXC_ILLEGAL_INSN)\n",
                   tc.name, static_cast<unsigned long long>(mcause));
      ok = false;
    }
    if (mepc != expected_mepc[idx]) {
      std::fprintf(stderr, "FAIL [trap/%s]: mepc=0x%llx != expected 0x%llx\n",
                   tc.name,
                   static_cast<unsigned long long>(mepc),
                   static_cast<unsigned long long>(expected_mepc[idx]));
      ok = false;
    }
    if (vstart_h != static_cast<uint64_t>(tc.vstart)) {
      std::fprintf(stderr, "FAIL [trap/%s]: vstart in handler=%llu != %u\n",
                   tc.name, static_cast<unsigned long long>(vstart_h), tc.vstart);
      ok = false;
    }
    for (size_t b = 0; b < nbytes; ++b) {
      const uint64_t w64 = ram.GetWord64(vd_out + (b & ~7ull));
      const uint8_t got = static_cast<uint8_t>((w64 >> ((b & 7u) * 8u)) & 0xFFu);
      const uint8_t exp = sentinels[idx * 128u + b];
      if (got != exp) {
        if (ok) {
          std::fprintf(stderr, "FAIL [trap/%s]: VRF clobbered at byte[%zu]: got=0x%02x expected=0x%02x\n",
                       tc.name, b, got, exp);
        }
        ok = false;
      }
    }

    if (ok) ++passed;
    else ++failed;
  }

  if (failed != 0u) {
    std::fprintf(stderr, "FAIL [rvv_viota_vid_traps]: %zu/%zu illegal trap cases passed, %zu FAILED\n",
                 passed, kNumRvvViotaVidTrapCases, failed);
    return false;
  }
  std::printf("PASS [rvv_viota_vid_traps]: %zu/%zu mandatory illegal-instruction traps EXACT MATCH "
              "(mcause=2, exact mepc, vstart preserved, 0 VRF clobber, cycles=%llu traps=%u)\n",
              passed, kNumRvvViotaVidTrapCases,
              static_cast<unsigned long long>(r.cycles), r.traps_seen);
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string mode = "all";
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--mode") == 0 && (i + 1) < argc) {
      mode = argv[++i];
    }
  }

  if (mode != "all" && mode != "functional" && mode != "traps") {
    std::fprintf(stderr, "ERROR: unknown --mode '%s' (expected: all | functional | traps)\n",
                 mode.c_str());
    return 1;
  }

  bool ok = true;
  if (mode == "all" || mode == "functional") {
    ok = RunFunctionalSuite() && ok;
  }
  if (mode == "all" || mode == "traps") {
    ok = RunTrapSuite() && ok;
  }
  if (!ok) {
    std::fprintf(stderr, "OVERALL FAIL: tb_w24_rvv_viota_vid (mode=%s)\n", mode.c_str());
    return 1;
  }
  std::printf("OVERALL PASS: tb_w24_rvv_viota_vid (mode=%s)\n", mode.c_str());
  return 0;
}
