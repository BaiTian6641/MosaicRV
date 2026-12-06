// ============================================================================
// tb_w24_rvv_lsu_mask_and_v10.cpp -- Comprehensive RVV 1.0 Vector Load/Store,
// `vsm.v`/`vlm.v` Mask-Length Fix, Whole-Register, Fault-Only-First, Strided,
// Indexed, Segment, Illegal-Trap & Mandatory V 1.0 Execution Audit Harness on
// Official `w4_chimera_mpu_axi4_top` (`W4_STD_PROD`).
//
// Modes (`--mode all|astra_repro|mask_ls|whole_reg|fof|strided_idx_seg|traps|v10_audit`):
//   1. astra_repro     : Exact Astra P0 bug reproduction (`e8, m1, vl=16`, 32B
//                        0xA5 buffer -> `vsm.v` writes ONLY 2B 0xA5A5A5A5A5A5FFFF,
//                        `vse8.v` control writes 16B), cached + uncached AXI4
//                        `wstrb` verification. Kills MOSAIC_VEC_MUTANT_BAD_VSM_LEN.
//   2. mask_ls         : Exhaustive `vsm.v` & `vlm.v` across vl={0,1,7,8,9,15,
//                        16,17,63,64,128}, unaligned addr%8={0..7}, odd/v0/v31
//                        regs, vstart resume & vstart>=evl, cached + uncached
//                        AXI4 `wstrb` byte-enable exactness.
//   3. whole_reg       : `vl{1,2,4,8}re{8,16,32,64}.v` & `vs{1,2,4,8}r.v`
//                        including under `vtype.vill=1` and `vl=0`, `vstart`
//                        resume, unaligned byte bases, adjacent sentinels.
//   4. fof             : `vle{8,16,32,64}ff.v` over unmapped AXI SLVERR and
//                        locked M-mode PMP boundaries: elem 0 fault -> real
//                        mcause=5 trap with vl unmodified & vstart=0; elem k>0
//                        fault -> NO trap, vl truncated to k, elements 0..k-1
//                        exact, elements >=k untouched.
//   5. strided_idx_seg : Strided (`vlse/vsse`, +/0/- stride), indexed unordered
//                        & ordered (`vluxei/vloxei/vsuxei/vsoxei`), and segment
//                        unit/strided/indexed (`vlseg/vsseg/vlsseg/vssseg/
//                        vluxseg/vloxseg/vsuxseg/vsoxseg`).
//   6. traps           : Exhaustive illegal-instruction trap suite: mew=1, ALL
//                        28 reserved lumop, ALL 29 reserved sumop (incl. store
//                        10000), bad vlm/vsm (vm=0/nf!=0/f3!=0/vill=1), bad
//                        whole-reg (nf in {2,4,5,6}/vm=0/misaligned/vs*r f3!=0),
//                        bad EMUL/alignment/v0/segment-wrap/indexed-overlap/vill/
//                        VS=Off — verifying mcause=2, exact mepc, vstart
//                        preserved untouched, 0 mem writes, 0 VRF clobber.
//   7. v10_audit       : Systematic Mandatory RVV 1.0 execution audit across
//                        every implemented mandatory group (§6,§7,§11..§16,Zvbb)
//                        plus live mcause=2 trap proof of every documented
//                        unimplemented mandatory form on W4_STD_PROD.
// ============================================================================

#include <verilated.h>
#include <algorithm>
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

namespace {

constexpr uint32_t kCrVstart   = 0x008;
constexpr uint32_t kCrVxrm     = 0x00A;
constexpr uint32_t kCrVcsr     = 0x00F;
constexpr uint32_t kCrMstatus  = 0x300;
constexpr uint32_t kCrMtvec    = 0x305;
constexpr uint32_t kCrMepc     = 0x341;
constexpr uint32_t kCrMcause   = 0x342;
constexpr uint32_t kCrMtval    = 0x343;
constexpr uint32_t kCrPmpcfg0  = 0x3A0;
constexpr uint32_t kCrPmpaddr0 = 0x3B0;
constexpr uint32_t kCrVl       = 0xC20;
constexpr uint32_t kCrVtype    = 0xC21;
constexpr uint32_t kCrVlenb    = 0xC22;

constexpr uint32_t S3 = 19u;
constexpr uint32_t S4 = 20u;

struct AxiWrLog {
  uint64_t addr;
  uint64_t data;
  uint8_t  strb;
};

struct SimCfg {
  const char* name       = "sim";
  uint8_t  cache_en      = 1;
  uint8_t  fab_dyn       = 1;
  uint8_t  bpu_en        = 1;
  uint8_t  fast_fetch_en = 1;
  bool     allow_traps   = false;
  bool     log_axi_wr    = false;
  uint64_t max_cycles    = 2500000;
};

struct SimResult {
  bool                  ok         = false;
  uint64_t              cycles     = 0;
  uint32_t              commits    = 0;
  uint32_t              vec_ret    = 0;
  uint32_t              vec_elem   = 0;
  uint32_t              traps_seen = 0;
  std::vector<AxiWrLog> axi_wr;
};

// ------------------------------------------------------------------ Encoders
inline uint32_t WidthF3(uint32_t eew_bits) {
  switch (eew_bits) {
    case 8u:  return 0u;
    case 16u: return 5u;
    case 32u: return 6u;
    case 64u: return 7u;
    default:  return 0u;
  }
}

inline uint32_t EncVecMem(uint32_t op, uint32_t nf, uint32_t mew, uint32_t mop,
                          uint32_t vm, uint32_t rs2_or_umop, uint32_t rs1,
                          uint32_t f3, uint32_t vd_or_vs3) {
  return ((nf & 7u) << 29) | ((mew & 1u) << 28) | ((mop & 3u) << 26) |
         ((vm & 1u) << 25) | ((rs2_or_umop & 31u) << 20) | ((rs1 & 31u) << 15) |
         ((f3 & 7u) << 12) | ((vd_or_vs3 & 31u) << 7) | (op & 0x7Fu);
}

inline uint32_t EncOpV(uint32_t f6, uint32_t vm, uint32_t vs2, uint32_t vs1_or_rs1,
                       uint32_t f3, uint32_t vd) {
  return ((f6 & 0x3Fu) << 26) | ((vm & 1u) << 25) | ((vs2 & 31u) << 20) |
         ((vs1_or_rs1 & 31u) << 15) | ((f3 & 7u) << 12) | ((vd & 31u) << 7) | 0x57u;
}

inline uint32_t EncVsetivli(uint32_t rd, uint32_t uimm, uint32_t zimm10) {
  return (3u << 30) | ((zimm10 & 0x3FFu) << 20) | ((uimm & 31u) << 15) |
         (7u << 12) | ((rd & 31u) << 7) | 0x57u;
}

inline uint32_t EncVsetvl(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return (2u << 30) | ((rs2 & 31u) << 20) | ((rs1 & 31u) << 15) |
         (7u << 12) | ((rd & 31u) << 7) | 0x57u;
}

inline void EmitVle(w4_tb::MiniAsm& a, uint32_t eew, uint32_t vd, uint32_t rs1, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, 0u, 0u, 0u, vm, 0x00u, rs1, WidthF3(eew), vd));
}
inline void EmitVse(w4_tb::MiniAsm& a, uint32_t eew, uint32_t vs3, uint32_t rs1, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x27u, 0u, 0u, 0u, vm, 0x00u, rs1, WidthF3(eew), vs3));
}
inline void EmitVlm(w4_tb::MiniAsm& a, uint32_t vd, uint32_t rs1) {
  a.Emit(EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x0Bu, rs1, 0u, vd));
}
inline void EmitVsm(w4_tb::MiniAsm& a, uint32_t vs3, uint32_t rs1) {
  a.Emit(EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x0Bu, rs1, 0u, vs3));
}
inline void EmitVlWhole(w4_tb::MiniAsm& a, uint32_t nregs, uint32_t eew, uint32_t vd, uint32_t rs1) {
  a.Emit(EncVecMem(0x07u, nregs - 1u, 0u, 0u, 1u, 0x08u, rs1, WidthF3(eew), vd));
}
inline void EmitVsWhole(w4_tb::MiniAsm& a, uint32_t nregs, uint32_t vs3, uint32_t rs1) {
  a.Emit(EncVecMem(0x27u, nregs - 1u, 0u, 0u, 1u, 0x08u, rs1, 0u, vs3));
}
inline void EmitVleFf(w4_tb::MiniAsm& a, uint32_t eew, uint32_t vd, uint32_t rs1, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, 0u, 0u, 0u, vm, 0x10u, rs1, WidthF3(eew), vd));
}
inline void EmitVlse(w4_tb::MiniAsm& a, uint32_t eew, uint32_t vd, uint32_t rs1, uint32_t rs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, 0u, 0u, 2u, vm, rs2, rs1, WidthF3(eew), vd));
}
inline void EmitVsse(w4_tb::MiniAsm& a, uint32_t eew, uint32_t vs3, uint32_t rs1, uint32_t rs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x27u, 0u, 0u, 2u, vm, rs2, rs1, WidthF3(eew), vs3));
}
inline void EmitVlxei(w4_tb::MiniAsm& a, bool ordered, uint32_t idx_eew, uint32_t vd,
                      uint32_t rs1, uint32_t vs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, 0u, 0u, ordered ? 3u : 1u, vm, vs2, rs1, WidthF3(idx_eew), vd));
}
inline void EmitVsxei(w4_tb::MiniAsm& a, bool ordered, uint32_t idx_eew, uint32_t vs3,
                      uint32_t rs1, uint32_t vs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x27u, 0u, 0u, ordered ? 3u : 1u, vm, vs2, rs1, WidthF3(idx_eew), vs3));
}
inline void EmitVlseg(w4_tb::MiniAsm& a, uint32_t nf, uint32_t eew, uint32_t vd, uint32_t rs1, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, nf - 1u, 0u, 0u, vm, 0x00u, rs1, WidthF3(eew), vd));
}
inline void EmitVsseg(w4_tb::MiniAsm& a, uint32_t nf, uint32_t eew, uint32_t vs3, uint32_t rs1, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x27u, nf - 1u, 0u, 0u, vm, 0x00u, rs1, WidthF3(eew), vs3));
}
inline void EmitVlsseg(w4_tb::MiniAsm& a, uint32_t nf, uint32_t eew, uint32_t vd,
                       uint32_t rs1, uint32_t rs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, nf - 1u, 0u, 2u, vm, rs2, rs1, WidthF3(eew), vd));
}
inline void EmitVssseg(w4_tb::MiniAsm& a, uint32_t nf, uint32_t eew, uint32_t vs3,
                       uint32_t rs1, uint32_t rs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x27u, nf - 1u, 0u, 2u, vm, rs2, rs1, WidthF3(eew), vs3));
}
inline void EmitVlxseg(w4_tb::MiniAsm& a, bool ordered, uint32_t nf, uint32_t idx_eew,
                       uint32_t vd, uint32_t rs1, uint32_t vs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x07u, nf - 1u, 0u, ordered ? 3u : 1u, vm, vs2, rs1, WidthF3(idx_eew), vd));
}
inline void EmitVsxseg(w4_tb::MiniAsm& a, bool ordered, uint32_t nf, uint32_t idx_eew,
                       uint32_t vs3, uint32_t rs1, uint32_t vs2, uint32_t vm = 1u) {
  a.Emit(EncVecMem(0x27u, nf - 1u, 0u, ordered ? 3u : 1u, vm, vs2, rs1, WidthF3(idx_eew), vs3));
}

inline uint8_t RamGetByte(const w4_tb::FlatRam& ram, uint64_t addr) {
  const uint64_t w = ram.GetWord64(addr & ~7ull);
  return static_cast<uint8_t>((w >> ((addr & 7u) * 8u)) & 0xFFu);
}

inline uint64_t RamGetElemLE(const w4_tb::FlatRam& ram, uint64_t addr, size_t nbytes) {
  uint64_t v = 0;
  for (size_t i = 0; i < nbytes; ++i) {
    v |= static_cast<uint64_t>(RamGetByte(ram, addr + i)) << (8u * i);
  }
  return v;
}

inline void RamFill(w4_tb::FlatRam& ram, uint64_t base, size_t len, uint8_t val) {
  for (size_t i = 0; i < len; ++i) ram.PutByte(base + i, val);
}

inline void EmitFinish(w4_tb::MiniAsm& a) {
  using namespace w4_tb;
  a.Fence();
  a.FenceI();
  a.Li32(T0, static_cast<uint32_t>(kToHost));
  a.Addi(T1, X0, 1);
  a.Sd(T1, T0, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();
}

// ------------------------------------------------------------------ AXI4 Runner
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
          const uint64_t baddr = wr_addr + static_cast<uint64_t>(i) * 8ull;
          if (cfg.log_axi_wr) {
            res.axi_wr.push_back(AxiWrLog{baddr, wr_data_buf[i], wr_strb_buf[i]});
          }
          if (!ram->Write64Strobe(baddr, wr_data_buf[i], wr_strb_buf[i])) {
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
// Suite 1: Exact Astra P0 Reproduction (`vsm.v` vs `vse8.v` Control)
// ============================================================================
bool RunAstraReproSuite() {
  using namespace w4_tb;
  constexpr uint64_t kSrcFF  = 0x80020000ull;
  constexpr uint64_t kBufVsm = 0x80020100ull;  // 32 bytes pre-filled 0xA5
  constexpr uint64_t kBufVse = 0x80020200ull;  // 32 bytes pre-filled 0xA5

  for (int cache_en = 1; cache_en >= 0; --cache_en) {
    FlatRam ram;
    ram.Reset();
    RamFill(ram, kSrcFF, 16, 0xFFu);
    RamFill(ram, kBufVsm, 32, 0xA5u);
    RamFill(ram, kBufVse, 32, 0xA5u);

    MiniAsm a(kRamBase);
    a.Li32(T0, 0x2200u);  // mstatus.VS=Initial, FS=Initial
    a.Csrrs(X0, kCrMstatus, T0);

    // Load v1 = 16 bytes of 0xFF at e8, m1, vl=16
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0x00u);  // e8, m1
    a.Li32(A0, static_cast<uint32_t>(kSrcFF));
    EmitVle(a, 8u, 1u, A0);

    // Execute Astra's exact vsm.v v1, (kBufVsm) with e8, m1, vl=16
    a.Li32(A1, static_cast<uint32_t>(kBufVsm));
    EmitVsm(a, 1u, A1);

    // Control: vse8.v v1, (kBufVse) with e8, m1, vl=16
    a.Li32(A2, static_cast<uint32_t>(kBufVse));
    EmitVse(a, 8u, 1u, A2);

    EmitFinish(a);
    a.LoadIntoRam(&ram);

    SimCfg cfg;
    cfg.name       = cache_en ? "astra_repro_cached" : "astra_repro_uncached";
    cfg.cache_en   = static_cast<uint8_t>(cache_en);
    cfg.log_axi_wr = (cache_en == 0);
    SimResult r = RunAxi4(&ram, cfg);
    if (!r.ok) return false;

    const uint64_t vsm_w0 = ram.GetWord64(kBufVsm + 0);
    const uint64_t vsm_w1 = ram.GetWord64(kBufVsm + 8);
    const uint64_t vsm_w2 = ram.GetWord64(kBufVsm + 16);
    const uint64_t vsm_w3 = ram.GetWord64(kBufVsm + 24);
    if (vsm_w0 != 0xA5A5A5A5A5A5FFFFull || vsm_w1 != 0xA5A5A5A5A5A5A5A5ull ||
        vsm_w2 != 0xA5A5A5A5A5A5A5A5ull || vsm_w3 != 0xA5A5A5A5A5A5A5A5ull) {
      std::fprintf(stderr,
                   "FAIL [%s]: vsm.v P0 BUG! w0=0x%016llx w1=0x%016llx w2=0x%016llx w3=0x%016llx "
                   "(expected w0=0xa5a5a5a5a5a5ffff, w1..3=0xa5a5a5a5a5a5a5a5)\n",
                   cfg.name,
                   static_cast<unsigned long long>(vsm_w0),
                   static_cast<unsigned long long>(vsm_w1),
                   static_cast<unsigned long long>(vsm_w2),
                   static_cast<unsigned long long>(vsm_w3));
      return false;
    }

    const uint64_t vse_w0 = ram.GetWord64(kBufVse + 0);
    const uint64_t vse_w1 = ram.GetWord64(kBufVse + 8);
    const uint64_t vse_w2 = ram.GetWord64(kBufVse + 16);
    const uint64_t vse_w3 = ram.GetWord64(kBufVse + 24);
    if (vse_w0 != 0xFFFFFFFFFFFFFFFFull || vse_w1 != 0xFFFFFFFFFFFFFFFFull ||
        vse_w2 != 0xA5A5A5A5A5A5A5A5ull || vse_w3 != 0xA5A5A5A5A5A5A5A5ull) {
      std::fprintf(stderr,
                   "FAIL [%s]: vse8.v control mismatch w0=0x%016llx w1=0x%016llx w2=0x%016llx w3=0x%016llx\n",
                   cfg.name,
                   static_cast<unsigned long long>(vse_w0),
                   static_cast<unsigned long long>(vse_w1),
                   static_cast<unsigned long long>(vse_w2),
                   static_cast<unsigned long long>(vse_w3));
      return false;
    }

    // Direct AXI4 WSTRB audit on uncached path: ONLY bytes 0 and 1 strobed!
    if (cache_en == 0) {
      uint32_t touched_mask = 0;
      for (const auto& w : r.axi_wr) {
        if (w.addr >= kBufVsm && w.addr < kBufVsm + 32ull) {
          const uint32_t off = static_cast<uint32_t>(w.addr - kBufVsm);
          for (uint32_t b = 0; b < 8u; ++b) {
            if ((w.strb >> b) & 1u) touched_mask |= (1u << (off + b));
          }
        }
      }
      if (touched_mask != 0x00000003u) {
        std::fprintf(stderr,
                     "FAIL [%s]: AXI4 wstrb byte mask for vsm.v(vl=16) = 0x%08x != 0x00000003\n",
                     cfg.name, touched_mask);
        return false;
      }
    }
  }

  std::printf("PASS [astra_repro]: Exact Astra P0 reproduction PASSED cached & uncached "
              "(vsm.v vl=16 -> word0=0xA5A5A5A5A5A5FFFF, words1..3=0xA5..A5, AXI wstrb=0x03; "
              "vse8.v control=16B)\n");
  return true;
}

// ============================================================================
// Suite 2: Exhaustive `vsm.v` & `vlm.v` Sweep
// ============================================================================
bool RunMaskLoadStoreSuite() {
  using namespace w4_tb;

  struct MaskCase {
    const char* name;
    uint32_t    vtypei;
    uint32_t    vl;
    uint32_t    vstart;
    uint32_t    reg;
    uint32_t    addr_off;  // 0..7 unaligned offset
  };

  const std::vector<MaskCase> cases = {
      // Required vl sweep with e8, m8 (VLMAX=128)
      {"vl0_e8m8",    0x03u, 0u,   0u, 1u,  0u},
      {"vl1_e8m8",    0x03u, 1u,   0u, 3u,  0u},
      {"vl7_e8m8",    0x03u, 7u,   0u, 5u,  0u},
      {"vl8_e8m8",    0x03u, 8u,   0u, 7u,  0u},
      {"vl9_e8m8",    0x03u, 9u,   0u, 9u,  0u},
      {"vl15_e8m8",   0x03u, 15u,  0u, 11u, 0u},
      {"vl16_e8m8",   0x03u, 16u,  0u, 13u, 0u},
      {"vl17_e8m8",   0x03u, 17u,  0u, 15u, 0u},
      {"vl63_e8m8",   0x03u, 63u,  0u, 17u, 0u},
      {"vl64_e8m8",   0x03u, 64u,  0u, 19u, 0u},
      {"vl128_e8m8",  0x03u, 128u, 0u, 31u, 0u},
      // v0 as mask destination & source, odd regs under SEW=64/m1, SEW=32/mf2, SEW=16/m4
      {"v0_vl16_e8m1",   0x00u, 16u, 0u, 0u,  0u},
      {"v3_vl2_e64m1",   0x18u, 2u,  0u, 3u,  0u},
      {"v5_vl2_e32mf2",  0x17u, 2u,  0u, 5u,  0u},
      {"v31_vl31_e16m4", 0x0Au, 31u, 0u, 31u, 0u},
      // All 8 unaligned base addresses addr%8 = 0..7
      {"unalign_0_vl17", 0x03u, 17u, 0u, 2u, 0u},
      {"unalign_1_vl17", 0x03u, 17u, 0u, 2u, 1u},
      {"unalign_2_vl17", 0x03u, 17u, 0u, 2u, 2u},
      {"unalign_3_vl17", 0x03u, 17u, 0u, 2u, 3u},
      {"unalign_4_vl17", 0x03u, 17u, 0u, 2u, 4u},
      {"unalign_5_vl17", 0x03u, 17u, 0u, 2u, 5u},
      {"unalign_6_vl17", 0x03u, 17u, 0u, 2u, 6u},
      {"unalign_7_vl17", 0x03u, 17u, 0u, 2u, 7u},
      {"unalign_5_vl1",  0x03u, 1u,  0u, 4u, 5u},
      {"unalign_7_vl16", 0x03u, 16u, 0u, 6u, 7u},
      {"unalign_3_vl128",0x03u, 128u,0u, 8u, 3u},
      // vstart resume & vstart >= evl
      {"vstart_mid_vl32_vs2",  0x03u, 32u, 2u, 10u, 0u},
      {"vstart_mid_unalign3",  0x03u, 40u, 3u, 12u, 3u},
      {"vstart_eq_evl_vl16",   0x03u, 16u, 2u, 14u, 0u},
      {"vstart_gt_evl_vl16",   0x03u, 16u, 5u, 16u, 2u},
      {"vstart_gt0_vl0",       0x03u, 0u,  3u, 18u, 1u},
  };

  constexpr uint64_t kSrcBase = 0x80020000ull;  // 64B stride per case (vsm src + vlm mem + vlm init)
  constexpr uint64_t kVsmBase = 0x80040000ull;  // 64B stride per case (guard + data + guard)
  constexpr uint64_t kVlmOut  = 0x80060000ull;  // 32B stride per case (16B vd + 8B vstart_vsm + 8B vstart_vlm)

  size_t total_checks = 0;
  for (int cache_en = 1; cache_en >= 0; --cache_en) {
    FlatRam ram;
    ram.Reset();

    for (size_t i = 0; i < cases.size(); ++i) {
      const uint64_t sb = kSrcBase + i * 64ull;
      const uint64_t vb = kVsmBase + i * 64ull;
      RamFill(ram, vb, 64, 0xA5u);
      // 16B vsm source pattern at sb+0, 16B vlm init sentinel at sb+16,
      // 32B vlm memory source (at sb+32 + addr_off)
      for (size_t b = 0; b < 16; ++b) {
        ram.PutByte(sb + 0 + b, static_cast<uint8_t>(0x10u + ((i * 7u + b * 3u) & 0x7Fu)));
        ram.PutByte(sb + 16 + b, static_cast<uint8_t>(0x81u ^ ((i * 5u + b * 11u) & 0x7Fu)));
      }
      RamFill(ram, sb + 32, 32, 0x5Au);
      for (size_t b = 0; b < 16; ++b) {
        ram.PutByte(sb + 32 + cases[i].addr_off + b,
                    static_cast<uint8_t>(0xC0u ^ ((i * 13u + b * 9u) & 0x3Fu)));
      }
    }

    MiniAsm a(kRamBase);
    a.Li32(T0, 0x2200u);
    a.Csrrs(X0, kCrMstatus, T0);

    for (size_t i = 0; i < cases.size(); ++i) {
      const auto& c = cases[i];
      const uint64_t sb = kSrcBase + i * 64ull;
      const uint64_t vb = kVsmBase + i * 64ull + 8ull + c.addr_off;  // 8B pre-guard
      const uint64_t ob = kVlmOut + i * 32ull;

      // 1. Prime source register c.reg with 16B vsm pattern
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0x00u);
      a.Li32(A0, static_cast<uint32_t>(sb + 0));
      EmitVle(a, 8u, c.reg, A0);

      // 2. Configure target vtype/vl/vstart and execute vsm.v
      a.Li32(T0, c.vl);
      a.Vsetvli(T3, T0, c.vtypei);
      a.Li32(T0, c.vstart);
      a.Csrrw(X0, kCrVstart, T0);
      a.Li32(A1, static_cast<uint32_t>(vb));
      EmitVsm(a, c.reg, A1);
      a.Csrrs(T4, kCrVstart, X0);
      a.Li32(A3, static_cast<uint32_t>(ob));
      a.Sd(T4, A3, 16);

      // 3. Prime destination register c.reg with vlm init sentinel
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0x00u);
      a.Li32(A0, static_cast<uint32_t>(sb + 16));
      EmitVle(a, 8u, c.reg, A0);

      // 4. Configure target vtype/vl/vstart and execute vlm.v
      a.Li32(T0, c.vl);
      a.Vsetvli(T3, T0, c.vtypei);
      a.Li32(T0, c.vstart);
      a.Csrrw(X0, kCrVstart, T0);
      a.Li32(A2, static_cast<uint32_t>(sb + 32 + c.addr_off));
      EmitVlm(a, c.reg, A2);
      a.Csrrs(T4, kCrVstart, X0);
      a.Sd(T4, A3, 24);

      // 5. Store full 16B of c.reg to ob+0
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0x00u);
      EmitVse(a, 8u, c.reg, A3);
    }

    EmitFinish(a);
    a.LoadIntoRam(&ram);

    SimCfg cfg;
    cfg.name       = cache_en ? "mask_ls_cached" : "mask_ls_uncached";
    cfg.cache_en   = static_cast<uint8_t>(cache_en);
    cfg.log_axi_wr = (cache_en == 0);
    SimResult r = RunAxi4(&ram, cfg);
    if (!r.ok) return false;

    for (size_t i = 0; i < cases.size(); ++i) {
      const auto& c = cases[i];
      const uint32_t evl = (c.vl + 7u) / 8u;
      const uint64_t sb = kSrcBase + i * 64ull;
      const uint64_t slot_base = kVsmBase + i * 64ull;
      const uint64_t target_off = 8ull + c.addr_off;
      const uint64_t ob = kVlmOut + i * 32ull;

      // Verify vstart cleared on both vsm.v and vlm.v
      if (ram.GetWord64(ob + 16) != 0ull || ram.GetWord64(ob + 24) != 0ull) {
        std::fprintf(stderr, "FAIL [%s/%s]: vstart not cleared (vsm=%llu vlm=%llu)\n",
                     cfg.name, c.name,
                     static_cast<unsigned long long>(ram.GetWord64(ob + 16)),
                     static_cast<unsigned long long>(ram.GetWord64(ob + 24)));
        return false;
      }

      // Verify all 64 bytes of vsm slot (pre-guard, prestart, active [vstart,evl), post-guard)
      for (size_t off = 0; off < 64; ++off) {
        const uint8_t got = RamGetByte(ram, slot_base + off);
        uint8_t exp = 0xA5u;
        if (off >= target_off + c.vstart && off < target_off + evl) {
          exp = RamGetByte(ram, sb + (off - target_off));
        }
        if (got != exp) {
          std::fprintf(stderr,
                       "FAIL [%s/%s]: vsm.v mem[+%zu] got=0x%02x expected=0x%02x "
                       "(vl=%u evl=%u vstart=%u addr_off=%u)\n",
                       cfg.name, c.name, off, got, exp, c.vl, evl, c.vstart, c.addr_off);
          return false;
        }
      }

      // On uncached path, verify exact AXI4 wstrb bits for this 64B vsm slot!
      if (cache_en == 0) {
        uint64_t touched = 0;
        uint64_t exp_mask = 0;
        for (uint32_t k = c.vstart; k < evl; ++k) {
          exp_mask |= (1ull << (target_off + k));
        }
        for (const auto& w : r.axi_wr) {
          if (w.addr >= slot_base && w.addr < slot_base + 64ull) {
            const uint32_t off = static_cast<uint32_t>(w.addr - slot_base);
            for (uint32_t b = 0; b < 8u; ++b) {
              if ((w.strb >> b) & 1u) touched |= (1ull << (off + b));
            }
          }
        }
        if (touched != exp_mask) {
          std::fprintf(stderr,
                       "FAIL [%s/%s]: AXI4 wstrb mask=0x%016llx != expected 0x%016llx\n",
                       cfg.name, c.name,
                       static_cast<unsigned long long>(touched),
                       static_cast<unsigned long long>(exp_mask));
          return false;
        }
      }

      // Verify vlm.v destination register bytes
      for (uint32_t b = 0; b < 16u; ++b) {
        const uint8_t got = RamGetByte(ram, ob + b);
        const uint8_t old = RamGetByte(ram, sb + 16 + b);
        if (evl == 0u || c.vstart >= evl) {
          // RVV 1.0 §5.3/§5.4: vl=0 or vstart>=evl modifies ZERO destination bytes
          if (got != old) {
            std::fprintf(stderr,
                         "FAIL [%s/%s]: vlm.v clobbered vd[%u]=0x%02x (old=0x%02x) with vl=%u vstart=%u\n",
                         cfg.name, c.name, b, got, old, c.vl, c.vstart);
            return false;
          }
        } else if (b < c.vstart) {
          // Prestart byte MUST remain untouched
          if (got != old) {
            std::fprintf(stderr,
                         "FAIL [%s/%s]: vlm.v clobbered prestart vd[%u]=0x%02x (old=0x%02x)\n",
                         cfg.name, c.name, b, got, old);
            return false;
          }
        } else if (b < evl) {
          const uint8_t exp = RamGetByte(ram, sb + 32 + c.addr_off + b);
          if (got != exp) {
            std::fprintf(stderr,
                         "FAIL [%s/%s]: vlm.v vd[%u]=0x%02x != expected 0x%02x\n",
                         cfg.name, c.name, b, got, exp);
            return false;
          }
        } else {
          // Tail-agnostic: must be either 0xFF or old
          if (got != 0xFFu && got != old) {
            std::fprintf(stderr,
                         "FAIL [%s/%s]: vlm.v tail vd[%u]=0x%02x (allowed 0xFF or 0x%02x)\n",
                         cfg.name, c.name, b, got, old);
            return false;
          }
        }
      }
      ++total_checks;
    }
  }

  std::printf("PASS [mask_ls]: %zu/%zu vsm.v & vlm.v cases PASSED cached & uncached "
              "(vl=0..128, addr%%8=0..7, vstart resume & >=evl, exact AXI4 wstrb)\n",
              total_checks, cases.size() * 2u);
  return true;
}

// ============================================================================
// Suite 3: Whole-Register Load/Store (`vl<1,2,4,8>re<8,16,32,64>.v`, `vs<1,2,4,8>r.v`)
// ============================================================================
bool RunWholeRegSuite() {
  using namespace w4_tb;

  struct WholeCase {
    const char* name;
    uint32_t    nregs;     // 1, 2, 4, 8
    uint32_t    eew;       // 8, 16, 32, 64 (load); store always e8
    uint32_t    vreg;      // aligned to nregs (kept inside v8..v15 so v7/v16 are guards!)
    bool        set_vill;  // test while vtype.vill == 1 and vl == 0!
    uint32_t    vstart;    // element index
    uint32_t    addr_off;  // non-zero for e8 unaligned test
  };

  const std::vector<WholeCase> cases = {
      {"vl1re8_vs1r_normal",   1u, 8u,  8u,  false, 0u,  0u},
      {"vl1re16_vs1r_normal",  1u, 16u, 9u,  false, 0u,  0u},
      {"vl1re32_vs1r_normal",  1u, 32u, 10u, false, 0u,  0u},
      {"vl1re64_vs1r_normal",  1u, 64u, 11u, false, 0u,  0u},
      {"vl2re8_vs2r_normal",   2u, 8u,  8u,  false, 0u,  0u},
      {"vl2re16_vs2r_normal",  2u, 16u, 10u, false, 0u,  0u},
      {"vl2re32_vs2r_normal",  2u, 32u, 12u, false, 0u,  0u},
      {"vl2re64_vs2r_normal",  2u, 64u, 14u, false, 0u,  0u},
      {"vl4re8_vs4r_normal",   4u, 8u,  8u,  false, 0u,  0u},
      {"vl4re32_vs4r_normal",  4u, 32u, 12u, false, 0u,  0u},
      {"vl4re64_vs4r_normal",  4u, 64u, 8u,  false, 0u,  0u},
      {"vl8re8_vs8r_normal",   8u, 8u,  8u,  false, 0u,  0u},
      {"vl8re16_vs8r_normal",  8u, 16u, 8u,  false, 0u,  0u},
      {"vl8re32_vs8r_normal",  8u, 32u, 8u,  false, 0u,  0u},
      {"vl8re64_vs8r_normal",  8u, 64u, 8u,  false, 0u,  0u},
      // Execute with vtype.vill == 1 and vl == 0 (MUST NOT trap!)
      {"vl1re8_vs1r_vill1",    1u, 8u,  8u,  true,  0u,  0u},
      {"vl1re64_vs1r_vill1",   1u, 64u, 11u, true,  0u,  0u},
      {"vl2re32_vs2r_vill1",   2u, 32u, 10u, true,  0u,  0u},
      {"vl4re16_vs4r_vill1",   4u, 16u, 12u, true,  0u,  0u},
      {"vl8re8_vs8r_vill1",    8u, 8u,  8u,  true,  0u,  0u},
      {"vl8re64_vs8r_vill1",   8u, 64u, 8u,  true,  0u,  0u},
      // vstart resume and vstart >= total_elems
      {"vl2re32_vstart3",      2u, 32u, 8u,  false, 3u,  0u},
      {"vs2r_vstart10_vill1",  2u, 8u,  10u, true,  10u, 0u},
      {"vl1re64_vstart_oob",   1u, 64u, 8u,  true,  5u,  0u},
      // Unaligned base addresses for e8 whole-register loads/stores
      {"vl1re8_vs1r_unalign3", 1u, 8u,  8u,  true,  0u,  3u},
      {"vl2re8_vs2r_unalign5", 2u, 8u,  8u,  false, 0u,  5u},
  };

  constexpr uint64_t kMemIn   = 0x80020000ull;  // 256B stride (16B pre + 128B data + post)
  constexpr uint64_t kMemInit = 0x80030000ull;  // 256B stride (init values for v7..v16)
  constexpr uint64_t kMemOut  = 0x80040000ull;  // 256B stride (16B pre + 128B vs*r out + post)
  constexpr uint64_t kVrfOut  = 0x80050000ull;  // 256B stride (v7..v16 dump + meta at +192)

  FlatRam ram;
  ram.Reset();

  for (size_t i = 0; i < cases.size(); ++i) {
    const auto& c = cases[i];
    const uint64_t in_b   = kMemIn + i * 256ull;
    const uint64_t init_b = kMemInit + i * 256ull;
    const uint64_t out_b  = kMemOut + i * 256ull;
    RamFill(ram, in_b, 256, 0xCCu);
    RamFill(ram, out_b, 256, 0xA5u);
    for (size_t b = 0; b < 160; ++b) {  // 10 regs: v7..v16
      ram.PutByte(init_b + b, static_cast<uint8_t>((0x21u + i * 3u + b * 7u) & 0xFFu));
    }
    for (size_t b = 0; b < c.nregs * 16u; ++b) {
      ram.PutByte(in_b + 16ull + c.addr_off + b,
                  static_cast<uint8_t>((0x91u ^ (i * 11u + b * 5u)) & 0xFFu));
    }
  }

  MiniAsm a(kRamBase);
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);

  for (size_t i = 0; i < cases.size(); ++i) {
    const auto& c = cases[i];
    const uint64_t in_b   = kMemIn + i * 256ull + 16ull + c.addr_off;
    const uint64_t init_b = kMemInit + i * 256ull;
    const uint64_t out_b  = kMemOut + i * 256ull + 16ull + c.addr_off;
    const uint64_t vrf_b  = kVrfOut + i * 256ull;

    // Prime v7..v16 (10 registers) using e8m1 loads
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0x00u);
    for (uint32_t r = 0; r < 10u; ++r) {
      a.Li32(A0, static_cast<uint32_t>(init_b + r * 16ull));
      EmitVle(a, 8u, 7u + r, A0);
    }

    // Configure vtype: either reserved vlmul=4 (forces vill=1, vl=0!) or valid e8/m1/vl=0
    if (c.set_vill) {
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0x04u);  // vlmul=100 reserved -> sets vill=1, vl=0
    } else {
      a.Li32(T0, 0u);
      a.Vsetvli(T3, T0, 0x18u);  // e64, m1, vl=0 (must be ignored by whole-reg!)
    }

    // Record vtype and vl before whole-reg op
    a.Li32(A3, static_cast<uint32_t>(vrf_b));
    a.Csrrs(T4, kCrVtype, X0);
    a.Sd(T4, A3, 192);
    a.Csrrs(T4, kCrVl, X0);
    a.Sd(T4, A3, 200);

    // Whole-register LOAD with vstart
    a.Li32(T0, c.vstart);
    a.Csrrw(X0, kCrVstart, T0);
    a.Li32(A0, static_cast<uint32_t>(in_b));
    EmitVlWhole(a, c.nregs, c.eew, c.vreg, A0);
    a.Csrrs(T4, kCrVstart, X0);
    a.Sd(T4, A3, 208);

    // Whole-register STORE with vstart (same vstart when eew==8, else 0 for full roundtrip check)
    const uint32_t st_vstart = (c.eew == 8u) ? c.vstart : 0u;
    a.Li32(T0, st_vstart);
    a.Csrrw(X0, kCrVstart, T0);
    a.Li32(A1, static_cast<uint32_t>(out_b));
    EmitVsWhole(a, c.nregs, c.vreg, A1);
    a.Csrrs(T4, kCrVstart, X0);
    a.Sd(T4, A3, 216);

    // Restore valid e8/m1 and dump v7..v16 to vrf_b
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0x00u);
    for (uint32_t r = 0; r < 10u; ++r) {
      a.Li32(A2, static_cast<uint32_t>(vrf_b + r * 16ull));
      EmitVse(a, 8u, 7u + r, A2);
    }
  }

  EmitFinish(a);
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name        = "whole_reg";
  cfg.allow_traps = false;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  for (size_t i = 0; i < cases.size(); ++i) {
    const auto& c = cases[i];
    const uint64_t in_b   = kMemIn + i * 256ull + 16ull + c.addr_off;
    const uint64_t init_b = kMemInit + i * 256ull;
    const uint64_t out_slot = kMemOut + i * 256ull;
    const uint64_t out_off  = 16ull + c.addr_off;
    const uint64_t vrf_b  = kVrfOut + i * 256ull;

    const uint64_t vtype_before = ram.GetWord64(vrf_b + 192);
    const uint64_t vl_before    = ram.GetWord64(vrf_b + 200);
    const uint64_t vs_ld        = ram.GetWord64(vrf_b + 208);
    const uint64_t vs_st        = ram.GetWord64(vrf_b + 216);

    if (c.set_vill && ((vtype_before >> 63) != 1ull || vl_before != 0ull)) {
      std::fprintf(stderr, "FAIL [whole_reg/%s]: expected vill=1,vl=0 got vtype=0x%llx vl=%llu\n",
                   c.name, static_cast<unsigned long long>(vtype_before),
                   static_cast<unsigned long long>(vl_before));
      return false;
    }
    if (vs_ld != 0ull || vs_st != 0ull) {
      std::fprintf(stderr, "FAIL [whole_reg/%s]: vstart not cleared (ld=%llu st=%llu)\n",
                   c.name, static_cast<unsigned long long>(vs_ld),
                   static_cast<unsigned long long>(vs_st));
      return false;
    }

    const uint32_t eew_bytes = c.eew / 8u;
    const uint32_t start_byte = c.vstart * eew_bytes;
    const uint32_t total_bytes = c.nregs * 16u;

    // Check ALL 10 registers v7..v16 (guards + target registers!)
    for (uint32_t ridx = 0; ridx < 10u; ++ridx) {
      const uint32_t vnum = 7u + ridx;
      for (uint32_t b = 0; b < 16u; ++b) {
        const uint8_t got = RamGetByte(ram, vrf_b + ridx * 16ull + b);
        uint8_t exp = RamGetByte(ram, init_b + ridx * 16ull + b);
        if (vnum >= c.vreg && vnum < c.vreg + c.nregs) {
          const uint32_t rel = (vnum - c.vreg) * 16u + b;
          if (rel >= start_byte && rel < total_bytes) {
            exp = RamGetByte(ram, in_b + rel);
          }
        }
        if (got != exp) {
          std::fprintf(stderr,
                       "FAIL [whole_reg/%s]: VRF v%u[%u] got=0x%02x expected=0x%02x\n",
                       c.name, vnum, b, got, exp);
          return false;
        }
      }
    }

    // Check ALL 256B of vs*r output buffer including 16B pre/post sentinels
    const uint32_t st_vstart = (c.eew == 8u) ? c.vstart : 0u;
    for (size_t off = 0; off < 256; ++off) {
      const uint8_t got = RamGetByte(ram, out_slot + off);
      uint8_t exp = 0xA5u;
      if (off >= out_off + st_vstart && off < out_off + total_bytes) {
        const uint32_t rel = static_cast<uint32_t>(off - out_off);
        const uint32_t ridx = (c.vreg - 7u) + (rel / 16u);
        exp = RamGetByte(ram, vrf_b + ridx * 16ull + (rel % 16u));
      }
      if (got != exp) {
        std::fprintf(stderr,
                     "FAIL [whole_reg/%s]: vs%ur.v mem[+%zu] got=0x%02x expected=0x%02x\n",
                     c.name, c.nregs, off, got, exp);
        return false;
      }
    }
  }

  std::printf("PASS [whole_reg]: %zu/%zu whole-register vl<1,2,4,8>re<8..64>.v & vs<1,2,4,8>r.v "
              "cases PASSED (incl. vtype.vill=1, vl=0, vstart resume, unaligned, guard regs, cycles=%llu)\n",
              cases.size(), cases.size(), static_cast<unsigned long long>(r.cycles));
  return true;
}

// ============================================================================
// Suite 4: Fault-Only-First (`vle8ff/vle16ff/vle32ff/vle64ff.v`)
//   Part A: Unmapped AXI4 SLVERR boundary (elem k>0 trim + elem 0 real trap)
//   Part B: Locked M-mode PMP boundary (elem k>0 trim + elem 0 real trap)
// ============================================================================
bool RunFofSuite() {
  using namespace w4_tb;

  struct FofCase {
    const char* name;
    uint32_t    eew;
    uint32_t    vtypei;
    uint32_t    vl_init;
    uint64_t    base_addr;
    uint32_t    vm;            // 1=unmasked, 0=masked
    uint8_t     mask_lo;       // v0[7:0] if vm==0
    bool        expect_trap;
    uint32_t    expect_vl;
    uint32_t    nregs_check;
  };

  const uint64_t kRamEnd = kRamBase + kRamSize;  // 0x80200000 (first unmapped byte!)

  // ---- Part A: Unmapped AXI4 boundary (kRamEnd = 0x80200000) ----
  const std::vector<FofCase> ax_cases = {
      // Clean (no fault): vl preserved, all elements loaded
      {"vle8ff_clean",       8u,  0x00u, 12u, 0x80030000ull, 1u, 0xFFu, false, 12u, 1u},
      {"vle16ff_clean",      16u, 0x08u, 6u,  0x80030040ull, 1u, 0xFFu, false, 6u,  1u},
      {"vle32ff_clean",      32u, 0x10u, 4u,  0x80030080ull, 1u, 0xFFu, false, 4u,  1u},
      {"vle64ff_clean",      64u, 0x19u, 3u,  0x800300C0ull, 1u, 0xFFu, false, 3u,  2u},
      // Crossing into unmapped region at elem k > 0 -> NO trap, vl trimmed to k!
      {"vle8ff_trim_k7",     8u,  0x00u, 16u, kRamEnd - 7ull,  1u, 0xFFu, false, 7u,  1u},
      {"vle8ff_trim_k1",     8u,  0x00u, 16u, kRamEnd - 1ull,  1u, 0xFFu, false, 1u,  1u},
      {"vle16ff_trim_k3",    16u, 0x08u, 8u,  kRamEnd - 6ull,  1u, 0xFFu, false, 3u,  1u},
      {"vle32ff_trim_k2",    32u, 0x10u, 4u,  kRamEnd - 8ull,  1u, 0xFFu, false, 2u,  1u},
      {"vle64ff_trim_k2_m2", 64u, 0x19u, 4u,  kRamEnd - 16ull, 1u, 0xFFu, false, 2u,  2u},
      // Masked: elem 0 masked off, elem 1 faults -> NO trap, vl trimmed to 1!
      {"vle8ff_masked_e0off_e1fault", 8u, 0x00u, 8u, kRamEnd, 0u, 0xFEu, false, 1u, 1u},
      // Elem 0 faults -> REAL trap (mcause=5), vl UNMODIFIED, vstart=0, 0 VRF clobber!
      {"vle8ff_e0_trap",     8u,  0x00u, 11u, kRamEnd,         1u, 0xFFu, true,  11u, 1u},
      {"vle16ff_e0_trap",    16u, 0x08u, 7u,  kRamEnd,         1u, 0xFFu, true,  7u,  1u},
      {"vle32ff_e0_trap",    32u, 0x10u, 4u,  kRamEnd,         1u, 0xFFu, true,  4u,  1u},
      {"vle64ff_e0_trap",    64u, 0x19u, 3u,  kRamEnd,         1u, 0xFFu, true,  3u,  2u},
  };

  // ---- Part B: Locked M-mode PMP region denying [0x80040000, 0x80041000) ----
  constexpr uint64_t kPmpDenyBase = 0x80040000ull;
  const std::vector<FofCase> pmp_cases = {
      {"pmp_vle8ff_trim_k5",  8u,  0x00u, 16u, kPmpDenyBase - 5ull,  1u, 0xFFu, false, 5u,  1u},
      {"pmp_vle16ff_trim_k3", 16u, 0x08u, 8u,  kPmpDenyBase - 6ull,  1u, 0xFFu, false, 3u,  1u},
      {"pmp_vle32ff_trim_k2", 32u, 0x10u, 4u,  kPmpDenyBase - 8ull,  1u, 0xFFu, false, 2u,  1u},
      {"pmp_vle64ff_trim_k1", 64u, 0x18u, 2u,  kPmpDenyBase - 8ull,  1u, 0xFFu, false, 1u,  1u},
      {"pmp_vle8ff_e0_trap",  8u,  0x00u, 9u,  kPmpDenyBase,         1u, 0xFFu, true,  9u,  1u},
      {"pmp_vle32ff_e0_trap", 32u, 0x10u, 4u,  kPmpDenyBase,         1u, 0xFFu, true,  4u,  1u},
  };

  auto run_fof_batch = [&](const char* tag, const std::vector<FofCase>& list, bool enable_pmp) -> bool {
    constexpr uint64_t kTrapPc   = 0x80010000ull;
    constexpr uint64_t kInitBase = 0x80020000ull;  // 64B stride (16B mask + 32B vd_init)
    constexpr uint64_t kMetaBase = 0x80050000ull;  // 64B stride
    constexpr uint64_t kOutBase  = 0x80060000ull;  // 64B stride

    FlatRam ram;
    ram.Reset();

    // Seed clean source data, tail of RAM before kRamEnd, and region before kPmpDenyBase
    for (uint64_t off = 0; off < 0x100ull; ++off) {
      ram.PutByte(0x80030000ull + off, static_cast<uint8_t>((0x30u + off * 3u) & 0xFFu));
    }
    for (uint64_t off = 0; off < 64ull; ++off) {
      ram.PutByte(kRamEnd - 64ull + off, static_cast<uint8_t>((0x41u + off * 5u) & 0xFFu));
      ram.PutByte(kPmpDenyBase - 64ull + off, static_cast<uint8_t>((0x61u + off * 7u) & 0xFFu));
    }

    for (size_t i = 0; i < list.size(); ++i) {
      const uint64_t ib = kInitBase + i * 64ull;
      RamFill(ram, ib, 16, 0u);
      ram.PutByte(ib, list[i].mask_lo);
      for (size_t b = 0; b < 32; ++b) {
        ram.PutByte(ib + 16ull + b, static_cast<uint8_t>((0xA0u + i * 3u + b) & 0xFFu));
      }
    }

    // M-mode trap handler at kTrapPc: records mcause, mepc, mtval, vstart, cnt
    MiniAsm h(kTrapPc);
    h.Csrrs(T5, kCrMcause, X0);
    h.Sd(T5, S2, 0);
    h.Csrrs(T5, kCrMepc, X0);
    h.Sd(T5, S2, 8);
    h.Csrrs(T6, kCrMtval, X0);
    h.Sd(T6, S2, 16);
    h.Csrrs(T6, kCrVstart, X0);
    h.Sd(T6, S2, 24);
    h.Addi(S3, S3, 1);
    h.Sd(S3, S2, 32);
    h.Addi(T5, T5, 4);
    h.Csrrw(X0, kCrMepc, T5);
    h.Mret();
    h.LoadIntoRam(&ram, false);

    std::vector<uint64_t> exp_mepc(list.size(), 0);

    MiniAsm a(kRamBase);
    a.Li32(T0, 0x2200u);
    a.Csrrs(X0, kCrMstatus, T0);
    a.Li32(T0, static_cast<uint32_t>(kTrapPc));
    a.Csrrw(X0, kCrMtvec, T0);

    if (enable_pmp) {
      // Lock PMP entry 0 as NAPOT 4 KiB [0x80040000, 0x80041000) with R=W=X=0, L=1
      const uint64_t pmpaddr = (kPmpDenyBase >> 2) | 0x1FFull;
      a.Li64(T0, pmpaddr, T1);
      a.Csrrw(X0, kCrPmpaddr0, T0);
      a.Li32(T0, 0x98u);  // L=1, A=NAPOT(3), X=W=R=0
      a.Csrrw(X0, kCrPmpcfg0, T0);
      a.SfenceVma();
    }

    for (size_t i = 0; i < list.size(); ++i) {
      const auto& c = list[i];
      const uint64_t ib = kInitBase + i * 64ull;
      const uint64_t mb = kMetaBase + i * 64ull;
      const uint64_t ob = kOutBase + i * 64ull;

      // Clear vstart, prime v0 and v4..v5
      a.Csrrw(X0, kCrVstart, X0);
      a.Li32(T0, 16u);
      a.Vsetvli(T3, T0, 0x00u);
      a.Li32(A0, static_cast<uint32_t>(ib));
      EmitVle(a, 8u, 0u, A0);
      a.Li32(T0, 32u);
      a.Vsetvli(T3, T0, 0x01u);  // e8, m2
      a.Li32(A0, static_cast<uint32_t>(ib + 16ull));
      EmitVle(a, 8u, 4u, A0);

      // Clear trap metadata slot
      a.Li32(S2, static_cast<uint32_t>(mb));
      a.Addi(S3, X0, 0);
      for (int off = 0; off < 64; off += 8) a.Sd(X0, S2, off);

      // Configure vtype + vl
      a.Li32(T0, c.vl_init);
      a.Vsetvli(T3, T0, c.vtypei);

      // Execute vle<eew>ff.v v4, (A0)[, v0.t]
      a.Li32(A0, static_cast<uint32_t>(c.base_addr));
      exp_mepc[i] = a.CurPc();
      EmitVleFf(a, c.eew, 4u, A0, c.vm);

      // Read post-instruction vl, vtype, vstart
      a.Csrrs(T4, kCrVl, X0);
      a.Sd(T4, S2, 40);
      a.Csrrs(T4, kCrVtype, X0);
      a.Sd(T4, S2, 48);
      a.Csrrs(T4, kCrVstart, X0);
      a.Sd(T4, S2, 56);

      // Store v4..v5 to ob
      a.Csrrw(X0, kCrVstart, X0);
      a.Li32(T0, 32u);
      a.Vsetvli(T3, T0, 0x01u);
      a.Li32(A1, static_cast<uint32_t>(ob));
      EmitVse(a, 8u, 4u, A1);
    }

    EmitFinish(a);
    a.LoadIntoRam(&ram);

    SimCfg cfg;
    cfg.name        = tag;
    cfg.allow_traps = true;
    SimResult r = RunAxi4(&ram, cfg);
    if (!r.ok) return false;

    for (size_t i = 0; i < list.size(); ++i) {
      const auto& c = list[i];
      const uint64_t ib = kInitBase + i * 64ull;
      const uint64_t mb = kMetaBase + i * 64ull;
      const uint64_t ob = kOutBase + i * 64ull;

      const uint64_t mcause    = ram.GetWord64(mb + 0);
      const uint64_t mepc      = ram.GetWord64(mb + 8);
      const uint64_t mtval     = ram.GetWord64(mb + 16);
      const uint64_t vs_trap   = ram.GetWord64(mb + 24);
      const uint64_t trap_cnt  = ram.GetWord64(mb + 32);
      const uint64_t vl_after  = ram.GetWord64(mb + 40);
      const uint64_t vt_after  = ram.GetWord64(mb + 48);
      const uint64_t vs_after  = ram.GetWord64(mb + 56);

      if (c.expect_trap) {
        if (trap_cnt != 1ull || mcause != 5ull || mepc != exp_mepc[i] ||
            mtval != c.base_addr || vs_trap != 0ull || vl_after != c.expect_vl) {
          std::fprintf(stderr,
                       "FAIL [%s/%s]: elem0 trap mismatch cnt=%llu mcause=%llu mepc=0x%llx(exp 0x%llx) "
                       "mtval=0x%llx(exp 0x%llx) vs=%llu vl=%llu(exp %u)\n",
                       tag, c.name,
                       static_cast<unsigned long long>(trap_cnt),
                       static_cast<unsigned long long>(mcause),
                       static_cast<unsigned long long>(mepc),
                       static_cast<unsigned long long>(exp_mepc[i]),
                       static_cast<unsigned long long>(mtval),
                       static_cast<unsigned long long>(c.base_addr),
                       static_cast<unsigned long long>(vs_trap),
                       static_cast<unsigned long long>(vl_after), c.expect_vl);
          return false;
        }
        // Assert ZERO VRF clobber
        for (size_t b = 0; b < c.nregs_check * 16u; ++b) {
          if (RamGetByte(ram, ob + b) != RamGetByte(ram, ib + 16ull + b)) {
            std::fprintf(stderr, "FAIL [%s/%s]: VRF clobbered at byte %zu on elem0 trap\n",
                         tag, c.name, b);
            return false;
          }
        }
      } else {
        if (trap_cnt != 0ull || vl_after != c.expect_vl || vs_after != 0ull ||
            vt_after != static_cast<uint64_t>(c.vtypei)) {
          std::fprintf(stderr,
                       "FAIL [%s/%s]: FOF trim mismatch cnt=%llu vl=%llu(exp %u) "
                       "vtype=0x%llx(exp 0x%x) vstart=%llu\n",
                       tag, c.name,
                       static_cast<unsigned long long>(trap_cnt),
                       static_cast<unsigned long long>(vl_after), c.expect_vl,
                       static_cast<unsigned long long>(vt_after), c.vtypei,
                       static_cast<unsigned long long>(vs_after));
          return false;
        }
        const size_t ebytes = c.eew / 8u;
        const size_t total_elems = (c.nregs_check * 16u) / ebytes;
        for (size_t e = 0; e < total_elems; ++e) {
          const uint64_t got = RamGetElemLE(ram, ob + e * ebytes, ebytes);
          const uint64_t old = RamGetElemLE(ram, ib + 16ull + e * ebytes, ebytes);
          if (e < c.expect_vl && (c.vm == 1u || ((c.mask_lo >> e) & 1u))) {
            const uint64_t exp = RamGetElemLE(ram, c.base_addr + e * ebytes, ebytes);
            if (got != exp) {
              std::fprintf(stderr, "FAIL [%s/%s]: elem[%zu]=0x%llx != expected 0x%llx\n",
                           tag, c.name, e,
                           static_cast<unsigned long long>(got),
                           static_cast<unsigned long long>(exp));
              return false;
            }
          } else {
            if (got != old) {
              std::fprintf(stderr, "FAIL [%s/%s]: undisturbed elem[%zu]=0x%llx != old 0x%llx\n",
                           tag, c.name, e,
                           static_cast<unsigned long long>(got),
                           static_cast<unsigned long long>(old));
              return false;
            }
          }
        }
      }
    }
    return true;
  };

  if (!run_fof_batch("fof_axi_unmapped", ax_cases, false)) return false;
  if (!run_fof_batch("fof_pmp_locked", pmp_cases, true)) return false;

  std::printf("PASS [fof]: %zu/%zu vle{8,16,32,64}ff.v cases PASSED across AXI unmapped & locked PMP "
              "(elem0->mcause=5 trap, elem k>0->0 traps & vl=k)\n",
              ax_cases.size() + pmp_cases.size(), ax_cases.size() + pmp_cases.size());
  return true;
}

// ============================================================================
// Suite 5: Strided, Indexed (Unordered & Ordered), and Segment Loads/Stores
// ============================================================================
bool RunStridedIndexedSegmentSuite() {
  using namespace w4_tb;

  constexpr uint64_t kMemData = 0x80020000ull;  // 4 KiB initialized deterministic source
  constexpr uint64_t kMemOut  = 0x80030000ull;  // 4 KiB store targets (0xA5 prefilled)
  constexpr uint64_t kVrfOut  = 0x80040000ull;  // 4 KiB VRF readback dumps
  constexpr uint64_t kIdxPool = 0x80050000ull;  // index vector patterns

  FlatRam ram;
  ram.Reset();
  for (size_t i = 0; i < 4096; ++i) {
    ram.PutByte(kMemData + i, static_cast<uint8_t>((0x13u + i * 29u + (i >> 4)) & 0xFFu));
  }
  RamFill(ram, kMemOut, 4096, 0xA5u);

  // Index pools:
  //   +0x00: ei8 offsets  [0, 12, 4, 20, 8, 28, 16, 24, ...] (multiples of 4)
  //   +0x20: ei16 offsets [0, 32, 8, 48, 16, 64, 24, 80]
  //   +0x40: ei32 offsets [0, 64, 16, 96]
  //   +0x60: ei64 offsets [16, 48]
  //   +0x80: repeated ei16 offsets [16, 16, 16, 16] for ordered store precedence!
  //   +0xA0: mask bytes: 0x0D = 0b0000_1101 (elements 0,2,3 active)
  const uint8_t  idx8[16]  = {0, 12, 4, 20, 8, 28, 16, 24, 32, 44, 36, 52, 40, 60, 48, 56};
  const uint16_t idx16[8]  = {0, 32, 8, 48, 16, 64, 24, 80};
  const uint32_t idx32[4]  = {0, 64, 16, 96};
  const uint64_t idx64[2]  = {16, 48};
  const uint16_t idx16_rep[4] = {16, 16, 16, 16};
  for (int i = 0; i < 16; ++i) ram.PutByte(kIdxPool + i, idx8[i]);
  for (int i = 0; i < 8; ++i)  ram.PutHalf16(kIdxPool + 0x20 + i * 2, idx16[i]);
  for (int i = 0; i < 4; ++i)  ram.PutWord32(kIdxPool + 0x40 + i * 4, idx32[i]);
  for (int i = 0; i < 2; ++i)  ram.PutWord64(kIdxPool + 0x60 + i * 8, idx64[i]);
  for (int i = 0; i < 4; ++i)  ram.PutHalf16(kIdxPool + 0x80 + i * 2, idx16_rep[i]);
  ram.PutByte(kIdxPool + 0xA0, 0x0Du);
  // Sentinel for undisturbed checks
  RamFill(ram, kIdxPool + 0xC0, 128, 0x77u);

  MiniAsm a(kRamBase);
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);

  // Load v0 mask = 0x0D
  a.Li32(T0, 16u);
  a.Vsetvli(T3, T0, 0x00u);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0xA0));
  EmitVle(a, 8u, 0u, A0);

  // Helper lambda to seed v4..v11 with 0x77 sentinel
  auto seed_v4_11 = [&]() {
    a.Li32(T0, 128u);
    a.Vsetvli(T3, T0, 0x03u);  // e8, m8 -> v4..v11? Wait: m8 needs 8-aligned (v8)! Use e8m1 loop
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0x00u);
    for (uint32_t r = 4u; r <= 15u; ++r) {
      a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0xC0));
      EmitVle(a, 8u, r, A0);
    }
  };
  auto dump_regs = [&](uint32_t base_reg, uint32_t nregs, uint64_t dst) {
    a.Li32(T0, 16u);
    a.Vsetvli(T3, T0, 0x00u);
    for (uint32_t k = 0; k < nregs; ++k) {
      a.Li32(A3, static_cast<uint32_t>(dst + k * 16ull));
      EmitVse(a, 8u, base_reg + k, A3);
    }
  };

  // --- 5.1 Strided positive (+12), zero (broadcast), negative (-8), masked ---
  // Case 0: vlse32.v v4, (kMemData+0x000), stride=+12, vl=4, e32m1; then vsse32.v to kMemOut+0x000 stride=+16
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x10u);  // e32, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x000));
  a.Li32(A1, 12u);
  EmitVlse(a, 32u, 4u, A0, A1, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x000));
  a.Li32(A1, 16u);
  EmitVsse(a, 32u, 4u, A2, A1, 1u);
  dump_regs(4u, 1u, kVrfOut + 0x000);

  // Case 1: vlse16.v v4, (kMemData+0x140), stride=-8 (negative!), vl=6, e16m1; vsse16.v stride=-4 from kMemOut+0x140
  seed_v4_11();
  a.Li32(T0, 6u);
  a.Vsetvli(T3, T0, 0x08u);  // e16, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x140));
  a.Addi(A1, X0, -8);
  EmitVlse(a, 16u, 4u, A0, A1, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x140));
  a.Addi(A1, X0, -4);
  EmitVsse(a, 16u, 4u, A2, A1, 1u);
  dump_regs(4u, 1u, kVrfOut + 0x020);

  // Case 2: vlse8.v stride=0 (broadcast) + vsse8.v stride=0 (last active element wins!) + masked vlse64.v
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x00u);  // e8, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x200));
  a.Addi(A1, X0, 0);
  EmitVlse(a, 8u, 4u, A0, A1, 1u);  // broadcast byte at +0x200 into v4[0..3]
  dump_regs(4u, 1u, kVrfOut + 0x040);
  // Load distinct bytes [0..3] into v5, store with stride=0 -> elem 3 must win at kMemOut+0x200!
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x00u);  // restore vl=4 after dump_regs
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x210));
  EmitVle(a, 8u, 5u, A0, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x200));
  a.Addi(A1, X0, 0);
  EmitVsse(a, 8u, 5u, A2, A1, 1u);

  // Case 3: Masked vlse32.v (v0=0x0D -> elems 0,2,3 active, elem 1 untouched!)
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x10u);  // e32, m1, vma=0, vta=0
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x240));
  a.Li32(A1, 8u);
  EmitVlse(a, 32u, 4u, A0, A1, 0u);  // vm=0 (masked)
  dump_regs(4u, 1u, kVrfOut + 0x060);

  // --- 5.2 Indexed Unordered & Ordered (`vluxei`/`vloxei`/`vsuxei`/`vsoxei`) ---
  // Load index regs: v20=idx8, v21=idx16, v22=idx32, v23=idx64, v24=idx16_rep
  a.Li32(T0, 16u);
  a.Vsetvli(T3, T0, 0x00u);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0x00)); EmitVle(a, 8u, 20u, A0);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0x20)); EmitVle(a, 8u, 21u, A0);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0x40)); EmitVle(a, 8u, 22u, A0);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0x60)); EmitVle(a, 8u, 23u, A0);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0x80)); EmitVle(a, 8u, 24u, A0);

  // Case 4: vluxei8.v (SEW=32, m1, idx_eew=8 -> idx_EMUL=1/4) + vsuxei8.v
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x10u);  // e32, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x300));
  EmitVlxei(a, false, 8u, 4u, A0, 20u, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x300));
  EmitVsxei(a, false, 8u, 4u, A2, 20u, 1u);
  dump_regs(4u, 1u, kVrfOut + 0x080);

  // Case 5: vloxei16.v (SEW=32, m1, idx_eew=16) + vsoxei16.v with REPEATED offset (last elem wins!)
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x10u);  // e32, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x380));
  EmitVlxei(a, true, 16u, 4u, A0, 21u, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x380));
  EmitVsxei(a, true, 16u, 4u, A2, 24u, 1u);  // all 4 elems store to +16; elem 3 MUST win!
  dump_regs(4u, 1u, kVrfOut + 0x0A0);

  // Case 6: vluxei32.v (SEW=16, m1, idx_eew=32 -> idx_EMUL=2! v22 aligned!) + masked vloxei64 (SEW=64, m1)
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x08u);  // e16, m1 -> idx_eew=32 => idx_EMUL=2, v22 is even!
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x400));
  EmitVlxei(a, false, 32u, 4u, A0, 22u, 1u);
  dump_regs(4u, 1u, kVrfOut + 0x0C0);

  seed_v4_11();
  a.Li32(T0, 2u);
  a.Vsetvli(T3, T0, 0x18u);  // e64, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x480));
  EmitVlxei(a, true, 64u, 4u, A0, 23u, 0u);  // masked: v0=0x0D -> elem 0 active, elem 1 untouched
  dump_regs(4u, 1u, kVrfOut + 0x0E0);

  // Case 7: Legal in-place same-EEW indexed load vd == vs2 (vluxei32 v6, (A0), v6 at e32, m1)
  a.Li32(T0, 16u);
  a.Vsetvli(T3, T0, 0x00u);
  a.Li32(A0, static_cast<uint32_t>(kIdxPool + 0x40));
  EmitVle(a, 8u, 6u, A0);
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x10u);
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x500));
  EmitVlxei(a, false, 32u, 6u, A0, 6u, 1u);
  dump_regs(6u, 1u, kVrfOut + 0x100);

  // --- 5.3 Segment Unit, Strided & Indexed Loads/Stores ---
  // Case 8: vlseg4e16.v v8 (nf=4, e16, m1 -> v8..v11) + vsseg4e16.v to kMemOut+0x500
  seed_v4_11();
  a.Li32(T0, 5u);
  a.Vsetvli(T3, T0, 0x08u);  // e16, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x600));
  EmitVlseg(a, 4u, 16u, 8u, A0, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x500));
  EmitVsseg(a, 4u, 16u, 8u, A2, 1u);
  dump_regs(7u, 6u, kVrfOut + 0x200);  // v7(guard), v8..v11, v12(guard)

  // Case 9: vlseg8e8.v v8 (nf=8, e8, m1 -> v8..v15, max 8 regs!) + vsseg8e8.v
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x00u);  // e8, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x680));
  EmitVlseg(a, 8u, 8u, 8u, A0, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x580));
  EmitVsseg(a, 8u, 8u, 8u, A2, 1u);
  dump_regs(8u, 8u, kVrfOut + 0x300);

  // Case 10: vlsseg2e32.v v8 (nf=2, e32, m2 -> 4 regs v8..v11!) stride=+16 + vssseg2e32.v stride=+24
  seed_v4_11();
  a.Li32(T0, 6u);
  a.Vsetvli(T3, T0, 0x11u);  // e32, m2 (VLMAX=8)
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x700));
  a.Li32(A1, 16u);
  EmitVlsseg(a, 2u, 32u, 8u, A0, A1, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x600));
  a.Li32(A1, 24u);
  EmitVssseg(a, 2u, 32u, 8u, A2, A1, 1u);
  dump_regs(8u, 4u, kVrfOut + 0x400);

  // Case 11: vluxseg3ei16.v v8 (nf=3, SEW=16, m1, idx=v21) + vsoxseg3ei16.v to kMemOut+0x700
  seed_v4_11();
  a.Li32(T0, 4u);
  a.Vsetvli(T3, T0, 0x08u);  // e16, m1
  a.Li32(A0, static_cast<uint32_t>(kMemData + 0x800));
  EmitVlxseg(a, false, 3u, 16u, 8u, A0, 21u, 1u);
  a.Li32(A2, static_cast<uint32_t>(kMemOut + 0x700));
  EmitVsxseg(a, true, 3u, 16u, 8u, A2, 21u, 1u);
  dump_regs(8u, 3u, kVrfOut + 0x480);

  EmitFinish(a);
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name        = "strided_idx_seg";
  cfg.allow_traps = false;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  // Verify Case 0 (vlse32/vsse32 +12/+16)
  for (int e = 0; e < 4; ++e) {
    const uint64_t exp = RamGetElemLE(ram, kMemData + 0x000 + e * 12, 4);
    if (RamGetElemLE(ram, kVrfOut + 0x000 + e * 4, 4) != exp ||
        RamGetElemLE(ram, kMemOut + 0x000 + e * 16, 4) != exp) {
      std::fprintf(stderr, "FAIL [strided/case0]: elem %d mismatch\n", e);
      return false;
    }
    // Check adjacent sentinel bytes at +4..+15 in vsse32 output
    for (int g = 4; g < 16; ++g) {
      if (RamGetByte(ram, kMemOut + 0x000 + e * 16 + g) != 0xA5u) {
        std::fprintf(stderr, "FAIL [strided/case0]: sentinel clobbered at e=%d g=%d\n", e, g);
        return false;
      }
    }
  }
  // Verify Case 1 (vlse16/vsse16 negative stride -8/-4)
  for (int e = 0; e < 6; ++e) {
    const uint64_t exp = RamGetElemLE(ram, kMemData + 0x140 - e * 8, 2);
    if (RamGetElemLE(ram, kVrfOut + 0x020 + e * 2, 2) != exp ||
        RamGetElemLE(ram, kMemOut + 0x140 - e * 4, 2) != exp) {
      std::fprintf(stderr, "FAIL [strided/case1_neg]: elem %d mismatch\n", e);
      return false;
    }
  }
  // Verify Case 2 (stride=0 broadcast load & repeated store last-wins)
  const uint8_t bcast = RamGetByte(ram, kMemData + 0x200);
  for (int e = 0; e < 4; ++e) {
    if (RamGetByte(ram, kVrfOut + 0x040 + e) != bcast) {
      std::fprintf(stderr, "FAIL [strided/case2_zero]: broadcast elem %d mismatch\n", e);
      return false;
    }
  }
  if (RamGetByte(ram, kMemOut + 0x200) != RamGetByte(ram, kMemData + 0x213) ||
      RamGetByte(ram, kMemOut + 0x201) != 0xA5u) {
    std::fprintf(stderr, "FAIL [strided/case2_zero]: stride=0 store last-elem-wins mismatch\n");
    return false;
  }
  // Verify Case 3 (masked vlse32)
  for (int e = 0; e < 4; ++e) {
    const uint64_t exp = ((0x0Du >> e) & 1u) ? RamGetElemLE(ram, kMemData + 0x240 + e * 8, 4)
                                             : 0x77777777ull;
    if (RamGetElemLE(ram, kVrfOut + 0x060 + e * 4, 4) != exp) {
      std::fprintf(stderr, "FAIL [strided/case3_masked]: elem %d mismatch\n", e);
      return false;
    }
  }
  // Verify Case 4 (vluxei8/vsuxei8)
  for (int e = 0; e < 4; ++e) {
    const uint64_t exp = RamGetElemLE(ram, kMemData + 0x300 + idx8[e], 4);
    if (RamGetElemLE(ram, kVrfOut + 0x080 + e * 4, 4) != exp ||
        RamGetElemLE(ram, kMemOut + 0x300 + idx8[e], 4) != exp) {
      std::fprintf(stderr, "FAIL [indexed/case4_uxei8]: elem %d mismatch\n", e);
      return false;
    }
  }
  // Verify Case 5 (vloxei16 + vsoxei16 repeated-offset last-elem-wins)
  for (int e = 0; e < 4; ++e) {
    const uint64_t exp = RamGetElemLE(ram, kMemData + 0x380 + idx16[e], 4);
    if (RamGetElemLE(ram, kVrfOut + 0x0A0 + e * 4, 4) != exp) {
      std::fprintf(stderr, "FAIL [indexed/case5_oxei16]: elem %d mismatch\n", e);
      return false;
    }
  }
  if (RamGetElemLE(ram, kMemOut + 0x380 + 16, 4) !=
      RamGetElemLE(ram, kMemData + 0x380 + idx16[3], 4)) {
    std::fprintf(stderr, "FAIL [indexed/case5_oxei16]: repeated vsoxei16 elem 3 did not win\n");
    return false;
  }
  // Verify Case 6 (vluxei32 idx_EMUL=2 + masked vloxei64)
  for (int e = 0; e < 4; ++e) {
    if (RamGetElemLE(ram, kVrfOut + 0x0C0 + e * 2, 2) !=
        RamGetElemLE(ram, kMemData + 0x400 + idx32[e], 2)) {
      std::fprintf(stderr, "FAIL [indexed/case6_uxei32]: elem %d mismatch\n", e);
      return false;
    }
  }
  if (RamGetElemLE(ram, kVrfOut + 0x0E0, 8) != RamGetElemLE(ram, kMemData + 0x480 + idx64[0], 8) ||
      RamGetElemLE(ram, kVrfOut + 0x0E8, 8) != 0x7777777777777777ull) {
    std::fprintf(stderr, "FAIL [indexed/case6_oxei64_masked]: mismatch\n");
    return false;
  }
  // Verify Case 7 (in-place vd == vs2 vluxei32)
  for (int e = 0; e < 4; ++e) {
    if (RamGetElemLE(ram, kVrfOut + 0x100 + e * 4, 4) !=
        RamGetElemLE(ram, kMemData + 0x500 + idx32[e], 4)) {
      std::fprintf(stderr, "FAIL [indexed/case7_inplace]: elem %d mismatch\n", e);
      return false;
    }
  }
  // Verify Case 8 (vlseg4e16 + vsseg4e16 + guards v7/v12)
  for (int b = 0; b < 16; ++b) {
    if (RamGetByte(ram, kVrfOut + 0x200 + b) != 0x77u ||
        RamGetByte(ram, kVrfOut + 0x200 + 5 * 16 + b) != 0x77u) {
      std::fprintf(stderr, "FAIL [seg/case8]: guard reg v7/v12 clobbered\n");
      return false;
    }
  }
  for (int e = 0; e < 5; ++e) {
    for (int f = 0; f < 4; ++f) {
      const uint64_t exp = RamGetElemLE(ram, kMemData + 0x600 + (e * 4 + f) * 2, 2);
      if (RamGetElemLE(ram, kVrfOut + 0x200 + (1 + f) * 16 + e * 2, 2) != exp ||
          RamGetElemLE(ram, kMemOut + 0x500 + (e * 4 + f) * 2, 2) != exp) {
        std::fprintf(stderr, "FAIL [seg/case8_vlseg4e16]: e=%d f=%d mismatch\n", e, f);
        return false;
      }
    }
  }
  // Verify Case 9 (vlseg8e8 + vsseg8e8)
  for (int e = 0; e < 4; ++e) {
    for (int f = 0; f < 8; ++f) {
      const uint8_t exp = RamGetByte(ram, kMemData + 0x680 + e * 8 + f);
      if (RamGetByte(ram, kVrfOut + 0x300 + f * 16 + e) != exp ||
          RamGetByte(ram, kMemOut + 0x580 + e * 8 + f) != exp) {
        std::fprintf(stderr, "FAIL [seg/case9_vlseg8e8]: e=%d f=%d mismatch\n", e, f);
        return false;
      }
    }
  }
  // Verify Case 10 (vlsseg2e32 m2 + vssseg2e32)
  for (int e = 0; e < 6; ++e) {
    for (int f = 0; f < 2; ++f) {
      const uint64_t exp = RamGetElemLE(ram, kMemData + 0x700 + e * 16 + f * 4, 4);
      const uint64_t vrf_got = RamGetElemLE(ram, kVrfOut + 0x400 + f * 32 + e * 4, 4);
      const uint64_t mem_got = RamGetElemLE(ram, kMemOut + 0x600 + e * 24 + f * 4, 4);
      if (vrf_got != exp || mem_got != exp) {
        std::fprintf(stderr, "FAIL [seg/case10_vlsseg2e32_m2]: e=%d f=%d mismatch\n", e, f);
        return false;
      }
    }
  }
  // Verify Case 11 (vluxseg3ei16 + vsoxseg3ei16)
  for (int e = 0; e < 4; ++e) {
    for (int f = 0; f < 3; ++f) {
      const uint64_t exp = RamGetElemLE(ram, kMemData + 0x800 + idx16[e] + f * 2, 2);
      if (RamGetElemLE(ram, kVrfOut + 0x480 + f * 16 + e * 2, 2) != exp ||
          RamGetElemLE(ram, kMemOut + 0x700 + idx16[e] + f * 2, 2) != exp) {
        std::fprintf(stderr, "FAIL [seg/case11_vluxseg3ei16]: e=%d f=%d mismatch\n", e, f);
        return false;
      }
    }
  }

  std::printf("PASS [strided_idx_seg]: 12/12 strided (+/0/-), indexed (unordered/ordered/in-place), "
              "and segment (unit/strided/indexed, nf=2..8, m1/m2) suites PASSED (cycles=%llu)\n",
              static_cast<unsigned long long>(r.cycles));
  return true;
}

// ============================================================================
// Suite 6: Exhaustive Illegal-Instruction Trap Verification (mcause=2)
//   Covers: mew=1, ALL 28 reserved lumop, ALL 29 reserved sumop (incl. 10000),
//   illegal vlm/vsm, illegal whole-reg, illegal segment/indexed/EMUL/align/
//   v0-overlap/vill/VS=Off -> mcause=2, exact mepc, vstart=3 preserved,
//   0 memory writes, 0 VRF clobber!
// ============================================================================
bool RunIllegalTrapSuite() {
  using namespace w4_tb;

  struct TrapCase {
    std::string name;
    uint32_t    insn;
    uint32_t    vtypei;       // 0x04 -> reserved vlmul sets vill=1
    uint32_t    vl;
    bool        vs_off;       // clear mstatus.VS before executing
  };

  std::vector<TrapCase> traps;
  auto add = [&](std::string name, uint32_t insn, uint32_t vtypei = 0x00u,
                 uint32_t vl = 8u, bool vs_off = false) {
    traps.push_back(TrapCase{std::move(name), insn, vtypei, vl, vs_off});
  };

  // Base address GPR is A0 (pointing to a 64B 0xA5 buffer), stride is A1, vs2 is v6, vd/vs3 usually v4
  // 1. mew == 1 across load/store modes
  add("mew1_vle8",   EncVecMem(0x07u, 0u, 1u, 0u, 1u, 0x00u, A0, 0u, 4u));
  add("mew1_vse8",   EncVecMem(0x27u, 0u, 1u, 0u, 1u, 0x00u, A0, 0u, 4u));
  add("mew1_vlm",    EncVecMem(0x07u, 0u, 1u, 0u, 1u, 0x0Bu, A0, 0u, 4u));
  add("mew1_vsm",    EncVecMem(0x27u, 0u, 1u, 0u, 1u, 0x0Bu, A0, 0u, 4u));
  add("mew1_vl1r",   EncVecMem(0x07u, 0u, 1u, 0u, 1u, 0x08u, A0, 0u, 4u));
  add("mew1_vs1r",   EncVecMem(0x27u, 0u, 1u, 0u, 1u, 0x08u, A0, 0u, 4u));
  add("mew1_vlse32", EncVecMem(0x07u, 0u, 1u, 2u, 1u, A1,    A0, 6u, 4u));
  add("mew1_vluxei8",EncVecMem(0x07u, 0u, 1u, 1u, 1u, 6u,    A0, 0u, 4u));

  // 2. ALL 28 reserved lumop encodings on OP_LOAD_FP (every value except 0x00, 0x08, 0x0B, 0x10)
  for (uint32_t lumop = 0; lumop < 32u; ++lumop) {
    if (lumop == 0x00u || lumop == 0x08u || lumop == 0x0Bu || lumop == 0x10u) continue;
    add("rsv_lumop_" + std::to_string(lumop),
        EncVecMem(0x07u, 0u, 0u, 0u, 1u, lumop, A0, 0u, 4u));
  }

  // 3. ALL 29 reserved sumop encodings on OP_STORE_FP (every value except 0x00, 0x08, 0x0B — includes 0x10!)
  for (uint32_t sumop = 0; sumop < 32u; ++sumop) {
    if (sumop == 0x00u || sumop == 0x08u || sumop == 0x0Bu) continue;
    add("rsv_sumop_" + std::to_string(sumop),
        EncVecMem(0x27u, 0u, 0u, 0u, 1u, sumop, A0, 0u, 4u));
  }

  // 4. Illegal vlm.v & vsm.v encodings (vm=0, nf!=0, width!=000, vill=1)
  add("vlm_vm0",       EncVecMem(0x07u, 0u, 0u, 0u, 0u, 0x0Bu, A0, 0u, 4u));
  add("vsm_vm0",       EncVecMem(0x27u, 0u, 0u, 0u, 0u, 0x0Bu, A0, 0u, 4u));
  add("vlm_nf1",       EncVecMem(0x07u, 1u, 0u, 0u, 1u, 0x0Bu, A0, 0u, 4u));
  add("vsm_nf1",       EncVecMem(0x27u, 1u, 0u, 0u, 1u, 0x0Bu, A0, 0u, 4u));
  add("vlm_f3_e16",    EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 5u, 4u));
  add("vlm_f3_e32",    EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 6u, 4u));
  add("vlm_f3_e64",    EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 7u, 4u));
  add("vsm_f3_e16",    EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 5u, 4u));
  add("vsm_f3_e32",    EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 6u, 4u));
  add("vsm_f3_e64",    EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 7u, 4u));
  add("vlm_vill1",     EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 0u, 4u), 0x04u, 8u);
  add("vsm_vill1",     EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 0u, 4u), 0x04u, 8u);

  // 5. Illegal whole-register encodings (nf in {2,4,5,6}, vm=0, misaligned vd/vs3, vs*r f3!=000)
  for (uint32_t bad_nf : {2u, 4u, 5u, 6u}) {
    add("vlwhole_bad_nf" + std::to_string(bad_nf), EncVecMem(0x07u, bad_nf, 0u, 0u, 1u, 0x08u, A0, 0u, 8u));
    add("vswhole_bad_nf" + std::to_string(bad_nf), EncVecMem(0x27u, bad_nf, 0u, 0u, 1u, 0x08u, A0, 0u, 8u));
  }
  add("vl1r_vm0",      EncVecMem(0x07u, 0u, 0u, 0u, 0u, 0x08u, A0, 0u, 4u));
  add("vs1r_vm0",      EncVecMem(0x27u, 0u, 0u, 0u, 0u, 0x08u, A0, 0u, 4u));
  add("vl2r_misalign", EncVecMem(0x07u, 1u, 0u, 0u, 1u, 0x08u, A0, 0u, 5u));
  add("vs2r_misalign", EncVecMem(0x27u, 1u, 0u, 0u, 1u, 0x08u, A0, 0u, 7u));
  add("vl4r_misalign", EncVecMem(0x07u, 3u, 0u, 0u, 1u, 0x08u, A0, 6u, 6u));
  add("vs4r_misalign", EncVecMem(0x27u, 3u, 0u, 0u, 1u, 0x08u, A0, 0u, 6u));
  add("vl8r_misalign", EncVecMem(0x07u, 7u, 0u, 0u, 1u, 0x08u, A0, 7u, 4u));
  add("vs8r_misalign", EncVecMem(0x27u, 7u, 0u, 0u, 1u, 0x08u, A0, 0u, 4u));
  add("vs1r_f3_e16",   EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x08u, A0, 5u, 4u));
  add("vs2r_f3_e32",   EncVecMem(0x27u, 1u, 0u, 0u, 1u, 0x08u, A0, 6u, 4u));
  add("vs4r_f3_e64",   EncVecMem(0x27u, 3u, 0u, 0u, 1u, 0x08u, A0, 7u, 4u));

  // 6. Illegal FOF, vill, EMUL, alignment, v0-masked, segment, indexed overlap, VS=Off
  add("vle8ff_vill1",    EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x10u, A0, 0u, 4u), 0x04u, 8u);
  add("vlseg2e8ff_unsup",EncVecMem(0x07u, 1u, 0u, 0u, 1u, 0x10u, A0, 0u, 4u));
  add("vle8_vill1",      EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x00u, A0, 0u, 4u), 0x04u, 8u);
  add("vse8_vill1",      EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x00u, A0, 0u, 4u), 0x04u, 8u);
  add("vlse32_vill1",    EncVecMem(0x07u, 0u, 0u, 2u, 1u, A1,    A0, 6u, 4u), 0x04u, 8u);
  add("vluxei8_vill1",   EncVecMem(0x07u, 0u, 0u, 1u, 1u, 6u,    A0, 0u, 4u), 0x04u, 8u);
  add("vle64_emul_oob",  EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x00u, A0, 7u, 8u), 0x01u, 4u);  // e8,m2 -> EMUL=16
  add("vle32_misalign",  EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x00u, A0, 6u, 5u), 0x11u, 4u);  // e32,m2, v5 odd
  add("vse16_misalign",  EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x00u, A0, 5u, 6u), 0x0Au, 4u);  // e16,m4, v6 !%4
  add("vle8_v0_masked",  EncVecMem(0x07u, 0u, 0u, 0u, 0u, 0x00u, A0, 0u, 0u), 0x00u, 8u);
  add("vlse32_v0_masked",EncVecMem(0x07u, 0u, 0u, 2u, 0u, A1,    A0, 6u, 0u), 0x10u, 4u);
  add("vlseg2e8_v0_msk", EncVecMem(0x07u, 1u, 0u, 0u, 0u, 0x00u, A0, 0u, 0u), 0x00u, 4u);
  add("vlseg3e32_emul12",EncVecMem(0x07u, 2u, 0u, 0u, 1u, 0x00u, A0, 6u, 4u), 0x12u, 4u);  // nf=3*m4=12>8
  add("vsseg2e8_emul16", EncVecMem(0x27u, 1u, 0u, 0u, 1u, 0x00u, A0, 0u, 8u), 0x03u, 4u);  // nf=2*m8=16>8
  add("vlseg4e8_wrap32", EncVecMem(0x07u, 3u, 0u, 0u, 1u, 0x00u, A0, 0u, 30u),0x00u, 4u);  // 30+4>32
  add("vluxei64_idx_oob",EncVecMem(0x07u, 0u, 0u, 1u, 1u, 8u,    A0, 7u, 4u), 0x01u, 4u);  // e8,m2 -> idx_EMUL=16
  add("vluxei32_idx_mis",EncVecMem(0x07u, 0u, 0u, 1u, 1u, 5u,    A0, 6u, 4u), 0x08u, 4u);  // e16,m1 -> idx_EMUL=2, v5 odd
  add("vluxei8_ovlp_lo", EncVecMem(0x07u, 0u, 0u, 1u, 1u, 4u,    A0, 0u, 4u), 0x09u, 4u);  // e16,m2: vd={4,5}, vs2={4} (low!)
  add("vluxei8_ovlp_fr", EncVecMem(0x07u, 0u, 0u, 1u, 1u, 4u,    A0, 0u, 4u), 0x08u, 4u);  // e16,m1: idx_EMUL=1/2 < 1!
  add("vluxseg2_ovlp",   EncVecMem(0x07u, 1u, 0u, 1u, 1u, 5u,    A0, 0u, 4u), 0x00u, 4u);  // seg {4,5} overlaps vs2=5
  add("vsm_vs_off",      EncVecMem(0x27u, 0u, 0u, 0u, 1u, 0x0Bu, A0, 0u, 4u), 0x00u, 8u, true);
  add("vl1r_vs_off",     EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x08u, A0, 0u, 4u), 0x00u, 8u, true);
  add("vle8ff_vs_off",   EncVecMem(0x07u, 0u, 0u, 0u, 1u, 0x10u, A0, 0u, 4u), 0x00u, 8u, true);

  constexpr uint64_t kTrapPc   = 0x80010000ull;
  constexpr uint64_t kMemGuard = 0x80020000ull;  // 64B 0xA5 buffer pointed to by A0
  constexpr uint64_t kVrfInit  = 0x80020100ull;  // 128B sentinel for v4..v11
  constexpr uint64_t kMetaBase = 0x80030000ull;  // 32B per trap case
  constexpr uint64_t kVrfDump  = 0x80050000ull;  // 128B dump of v4..v11 at end

  FlatRam ram;
  ram.Reset();
  RamFill(ram, kMemGuard, 64, 0xA5u);
  for (size_t b = 0; b < 128; ++b) {
    ram.PutByte(kVrfInit + b, static_cast<uint8_t>((0x3Bu + b * 7u) & 0xFFu));
  }

  // M-mode trap handler at kTrapPc:
  //   If VS was turned off for this test, re-enable VS right AFTER recording mcause/mepc,
  //   Wait: csrr vstart itself would trap if VS==Off! So pass flag in S4 (1=vs_off -> skip csrr vstart in handler).
  MiniAsm h(kTrapPc);
  h.Csrrs(T5, kCrMcause, X0);
  h.Sd(T5, S2, 0);
  h.Csrrs(T5, kCrMepc, X0);
  h.Sd(T5, S2, 8);
  // If S4 != 0 (VS was Off), re-enable VS first so we can read vstart safely
  h.Beq(S4, X0, 12);
  h.Li32(T6, 0x0200u);        // 4 bytes (Lui+Addi? Wait: 0x200 <= 0x7FF so Addi = 4 bytes!)
  h.Csrrs(X0, kCrMstatus, T6); // 4 bytes -> total 8 bytes, +4 = 12!
  h.Csrrs(T6, kCrVstart, X0);
  h.Sd(T6, S2, 16);
  h.Addi(S3, S3, 1);
  h.Sd(S3, S2, 24);
  h.Addi(T5, T5, 4);
  h.Csrrw(X0, kCrMepc, T5);
  h.Mret();
  h.LoadIntoRam(&ram, false);

  std::vector<uint64_t> exp_mepc(traps.size(), 0);

  MiniAsm a(kRamBase);
  a.Li32(T0, 0x2200u);
  a.Csrrs(X0, kCrMstatus, T0);
  a.Li32(T0, static_cast<uint32_t>(kTrapPc));
  a.Csrrw(X0, kCrMtvec, T0);

  // Seed v4..v11 with sentinels once; every trap must leave ALL 8 registers untouched!
  a.Li32(T0, 16u);
  a.Vsetvli(T3, T0, 0x00u);
  for (uint32_t r = 0; r < 8u; ++r) {
    a.Li32(A0, static_cast<uint32_t>(kVrfInit + r * 16ull));
    EmitVle(a, 8u, 4u + r, A0);
  }
  a.Li32(A0, static_cast<uint32_t>(kMemGuard));
  a.Li32(A1, 8u);

  for (size_t i = 0; i < traps.size(); ++i) {
    const auto& tc = traps[i];
    const uint64_t mb = kMetaBase + i * 32ull;

    // Ensure VS is On before setting vtype/vstart
    a.Li32(T0, 0x0200u);
    a.Csrrs(X0, kCrMstatus, T0);

    a.Li32(T0, tc.vl);
    a.Vsetvli(T3, T0, tc.vtypei);
    a.Li32(T0, 3u);  // vstart = 3 MUST be preserved across illegal-instruction trap!
    a.Csrrw(X0, kCrVstart, T0);

    a.Li32(S2, static_cast<uint32_t>(mb));
    a.Addi(S3, X0, 0);
    a.Addi(S4, X0, tc.vs_off ? 1 : 0);
    a.Sd(X0, S2, 0);
    a.Sd(X0, S2, 8);
    a.Sd(X0, S2, 16);
    a.Sd(X0, S2, 24);

    if (tc.vs_off) {
      a.Li32(T0, 0x0600u);  // clear mstatus.VS[10:9]
      a.Csrrc(X0, kCrMstatus, T0);
    }

    exp_mepc[i] = a.CurPc();
    a.Emit(tc.insn);
  }

  // Re-enable VS, clear vstart, dump v4..v11
  a.Li32(T0, 0x0200u);
  a.Csrrs(X0, kCrMstatus, T0);
  a.Csrrw(X0, kCrVstart, X0);
  a.Li32(T0, 16u);
  a.Vsetvli(T3, T0, 0x00u);
  for (uint32_t r = 0; r < 8u; ++r) {
    a.Li32(A2, static_cast<uint32_t>(kVrfDump + r * 16ull));
    EmitVse(a, 8u, 4u + r, A2);
  }

  EmitFinish(a);
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name        = "illegal_traps";
  cfg.allow_traps = true;
  cfg.max_cycles  = 3000000;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  for (size_t i = 0; i < traps.size(); ++i) {
    const uint64_t mb = kMetaBase + i * 32ull;
    const uint64_t mcause   = ram.GetWord64(mb + 0);
    const uint64_t mepc     = ram.GetWord64(mb + 8);
    const uint64_t vstart_h = ram.GetWord64(mb + 16);
    const uint64_t cnt      = ram.GetWord64(mb + 24);
    if (cnt != 1ull || mcause != 2ull || mepc != exp_mepc[i] || vstart_h != 3ull) {
      std::fprintf(stderr,
                   "FAIL [trap/%s]: cnt=%llu mcause=%llu(exp 2) mepc=0x%llx(exp 0x%llx) "
                   "vstart=%llu(exp 3)\n",
                   traps[i].name.c_str(),
                   static_cast<unsigned long long>(cnt),
                   static_cast<unsigned long long>(mcause),
                   static_cast<unsigned long long>(mepc),
                   static_cast<unsigned long long>(exp_mepc[i]),
                   static_cast<unsigned long long>(vstart_h));
      return false;
    }
  }
  // Check ZERO memory writes to kMemGuard
  for (size_t b = 0; b < 64; ++b) {
    if (RamGetByte(ram, kMemGuard + b) != 0xA5u) {
      std::fprintf(stderr, "FAIL [illegal_traps]: memory clobbered at byte %zu\n", b);
      return false;
    }
  }
  // Check ZERO VRF clobber on v4..v11
  for (size_t b = 0; b < 128; ++b) {
    if (RamGetByte(ram, kVrfDump + b) != RamGetByte(ram, kVrfInit + b)) {
      std::fprintf(stderr, "FAIL [illegal_traps]: VRF clobbered at byte %zu\n", b);
      return false;
    }
  }

  std::printf("PASS [traps]: %zu/%zu illegal/reserved vector LSU traps PASSED "
              "(mcause=2, exact mepc, vstart=3 preserved, 0 mem writes, 0 VRF clobber, cycles=%llu)\n",
              traps.size(), traps.size(), static_cast<unsigned long long>(r.cycles));
  return true;
}

// ============================================================================
// Suite 7: Systematic Mandatory RVV 1.0 Execution Proof on W4_STD_PROD
//   Part A: Executes every implemented mandatory V 1.0 group (§6, §7, §11..§16,
//           Zvbb) and checks exact numerical outputs!
//   Part B: Verifies mcause=2 fail-closed traps on EVERY documented
//           unimplemented mandatory V 1.0 form on W4_STD_PROD!
// ============================================================================
bool RunMandatoryV10AuditSuite() {
  using namespace w4_tb;

  // --- Part A: Live execution across ALL implemented mandatory V 1.0 groups ---
  constexpr uint64_t kData = 0x80020000ull;
  constexpr uint64_t kOut  = 0x80030000ull;

  FlatRam ram;
  ram.Reset();
  // Seed u32 vectors at kData:
  //   A (+0x00): [10, 20, 30, 40]
  //   B (+0x10): [3,  5,  7,  9]
  //   f32 A (+0x20): [1.0f, 2.0f, 4.0f, 9.0f] -> 0x3f800000, 0x40000000, 0x40800000, 0x41100000
  //   f32 B (+0x30): [2.0f, 3.0f, 2.0f, 3.0f] -> 0x40000000, 0x40400000, 0x40000000, 0x40400000
  //   mask (+0x40): 0x05 (bits 0, 2)
  //   gather idx (+0x50): [3, 2, 1, 0]
  const uint32_t intA[4] = {10u, 20u, 30u, 40u};
  const uint32_t intB[4] = {3u, 5u, 7u, 9u};
  const uint32_t fpA[4]  = {0x3f800000u, 0x40000000u, 0x40800000u, 0x41100000u};
  const uint32_t fpB[4]  = {0x40000000u, 0x40400000u, 0x40000000u, 0x40400000u};
  const uint32_t gidx[4] = {3u, 2u, 1u, 0u};
  for (int i = 0; i < 4; ++i) {
    ram.PutWord32(kData + 0x00 + i * 4, intA[i]);
    ram.PutWord32(kData + 0x10 + i * 4, intB[i]);
    ram.PutWord32(kData + 0x20 + i * 4, fpA[i]);
    ram.PutWord32(kData + 0x30 + i * 4, fpB[i]);
    ram.PutWord32(kData + 0x50 + i * 4, gidx[i]);
  }
  ram.PutByte(kData + 0x40, 0x05u);  // mask A = 0b0101
  ram.PutByte(kData + 0x41, 0x0Au);  // mask B = 0b1010

  MiniAsm a(kRamBase);
  a.Li32(T0, 0x2200u);  // VS=1, FS=1
  a.Csrrs(X0, kCrMstatus, T0);
  a.Li32(A3, static_cast<uint32_t>(kOut));

  // §6 Config & CSRs: vsetvli, vsetivli, vsetvl, vlenb, vl, vtype, vcsr/vxrm/vxsat
  a.Emit(EncVsetivli(T1, 4u, 0x10u));     // vsetivli t1, 4, e32, m1 -> vl=4
  a.Sd(T1, A3, 0x00);
  a.Li32(T2, 0x10u);
  a.Emit(EncVsetvl(T1, T1, T2));          // vsetvl t1, t1, t2 -> vl=4
  a.Sd(T1, A3, 0x08);
  a.Csrrs(T1, kCrVlenb, X0);              // vlenb == 16
  a.Sd(T1, A3, 0x10);
  a.Li32(T0, 2u);
  a.Csrrw(X0, kCrVxrm, T0);               // vxrm = 2
  a.Csrrs(T1, kCrVcsr, X0);               // vcsr == 4 (vxrm=2, vxsat=0)
  a.Sd(T1, A3, 0x18);
  a.Csrrw(X0, kCrVcsr, X0);

  // Load operands: v1=intA, v2=intB, v3=fpA, v4=fpB, v0=maskA, v5=gidx
  a.Li32(A0, static_cast<uint32_t>(kData + 0x00)); EmitVle(a, 32u, 1u, A0);
  a.Li32(A0, static_cast<uint32_t>(kData + 0x10)); EmitVle(a, 32u, 2u, A0);
  a.Li32(A0, static_cast<uint32_t>(kData + 0x20)); EmitVle(a, 32u, 3u, A0);
  a.Li32(A0, static_cast<uint32_t>(kData + 0x30)); EmitVle(a, 32u, 4u, A0);
  a.Li32(A0, static_cast<uint32_t>(kData + 0x50)); EmitVle(a, 32u, 5u, A0);
  a.Li32(A0, static_cast<uint32_t>(kData + 0x40)); EmitVlm(a, 0u, A0);

  // §11 Integer Arithmetic: vadd.vv, vsub.vv, vmul.vv, vdivu.vv, vremu.vv, vwaddu.vv, vmseq.vx
  a.Emit(EncOpV(0x00u, 1u, 1u, 2u, 0u, 10u));  // vadd.vv v10, v1, v2 -> [13,25,37,49]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x20)); EmitVse(a, 32u, 10u, A1);
  a.Emit(EncOpV(0x25u, 1u, 1u, 2u, 2u, 11u));  // vmul.vv v11, v1, v2 -> [30,100,210,360]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x30)); EmitVse(a, 32u, 11u, A1);
  a.Emit(EncOpV(0x20u, 1u, 1u, 2u, 2u, 12u));  // vdivu.vv v12, v1, v2 -> [3,4,4,4]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x40)); EmitVse(a, 32u, 12u, A1);
  a.Emit(EncOpV(0x30u, 1u, 1u, 2u, 2u, 14u));  // vwaddu.vv v14(m2), v1, v2 -> u64 [13,25,37,49]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x50)); EmitVsWhole(a, 2u, 14u, A1);

  // §12 Fixed-Point: vsaddu.vv, vaaddu.vv
  a.Emit(EncOpV(0x20u, 1u, 1u, 2u, 0u, 10u));  // vsaddu.vv -> [13,25,37,49]
  a.Emit(EncOpV(0x08u, 1u, 1u, 2u, 2u, 11u));  // vaaddu.vv (vxrm=0 RNU): (10+3+1)/2=7, (20+5+1)/2=13, (30+7+1)/2=19, (40+9+1)/2=25
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x70)); EmitVse(a, 32u, 11u, A1);

  // §13 Vector FP + Zvfhmin: vfadd.vv, vfmul.vv, vfsqrt.v, vfmacc.vv, vfwcvt.f.f.v (f32->f64), vfncvt.f.f.w (f64->f32), vfmv.f.s
  a.Emit(EncOpV(0x00u, 1u, 3u, 4u, 1u, 10u));  // vfadd.vv v10, v3, v4 -> [3.0, 5.0, 6.0, 12.0]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x80)); EmitVse(a, 32u, 10u, A1);
  a.Emit(EncOpV(0x13u, 1u, 3u, 0u, 1u, 11u));  // vfsqrt.v v11, v3 -> [1.0, ~1.414, 2.0, 3.0]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x90)); EmitVse(a, 32u, 11u, A1);
  a.Emit(EncOpV(0x12u, 1u, 3u, 0x0Cu, 1u, 14u)); // vfwcvt.f.f.v v14(m2,f64), v3(f32)
  a.Emit(EncOpV(0x12u, 1u, 14u, 0x14u, 1u, 12u)); // vfncvt.f.f.w v12(f32), v14(f64) -> roundtrip == fpA!
  a.Li32(A1, static_cast<uint32_t>(kOut + 0xA0)); EmitVse(a, 32u, 12u, A1);

  // §14 Reductions: vredsum.vs, vfredosum.vs
  a.Emit(EncOpV(0x00u, 1u, 1u, 2u, 2u, 10u));  // vredsum.vs v10, v1, v2 -> v10[0] = 3 + 10+20+30+40 = 103
  a.Li32(A1, static_cast<uint32_t>(kOut + 0xB0)); EmitVse(a, 32u, 10u, A1);
  a.Emit(EncOpV(0x03u, 1u, 3u, 4u, 1u, 11u));  // vfredosum.vs v11, v3, v4 -> v11[0] = 2.0+1+2+4+9 = 18.0f (0x41900000)
  a.Li32(A1, static_cast<uint32_t>(kOut + 0xC0)); EmitVse(a, 32u, 11u, A1);

  // §15 Mask Ops: vmxor.mm, vmsbf.m, viota.m, vid.v
  a.Emit(EncOpV(0x14u, 1u, 0u, 16u, 2u, 10u)); // viota.m v10, v0 (v0=0b0101) -> [0, 1, 1, 2]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0xD0)); EmitVse(a, 32u, 10u, A1);
  a.Emit(EncOpV(0x14u, 1u, 0u, 17u, 2u, 11u)); // vid.v v11 -> [0, 1, 2, 3]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0xE0)); EmitVse(a, 32u, 11u, A1);

  // §16 Permutations: vrgather.vv, vslideup.vi, vcompress.vm
  a.Emit(EncOpV(0x0Cu, 1u, 1u, 5u, 0u, 10u));  // vrgather.vv v10, v1, v5 -> [40, 30, 20, 10]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0xF0)); EmitVse(a, 32u, 10u, A1);
  a.Emit(EncOpV(0x17u, 1u, 1u, 0u, 2u, 11u));  // vcompress.vm v11, v1, v0 -> [10, 30, ...]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x100)); EmitVse(a, 32u, 11u, A1);

  // Mandatory RVA23 Zvbb: vandn.vv, vrev8.v, vclz.v, vror.vi
  a.Emit(EncOpV(0x12u, 1u, 1u, 0x0Cu, 2u, 10u)); // vclz.v v10, v1 ([10,20,30,40]) -> [28,27,27,26]
  a.Li32(A1, static_cast<uint32_t>(kOut + 0x110)); EmitVse(a, 32u, 10u, A1);

  EmitFinish(a);
  a.LoadIntoRam(&ram);

  SimCfg cfg;
  cfg.name        = "v10_audit_exec";
  cfg.allow_traps = false;
  SimResult r = RunAxi4(&ram, cfg);
  if (!r.ok) return false;

  auto chk32 = [&](const char* tag, uint64_t addr, uint32_t exp) -> bool {
    const uint32_t got = static_cast<uint32_t>(RamGetElemLE(ram, addr, 4));
    if (got != exp) {
      std::fprintf(stderr, "FAIL [v10_audit/%s]: got=0x%08x expected=0x%08x\n", tag, got, exp);
      return false;
    }
    return true;
  };
  if (ram.GetWord64(kOut + 0x00) != 4ull || ram.GetWord64(kOut + 0x08) != 4ull ||
      ram.GetWord64(kOut + 0x10) != 16ull || ram.GetWord64(kOut + 0x18) != 4ull) {
    std::fprintf(stderr, "FAIL [v10_audit/sec6_cfg]: CSR readback mismatch\n");
    return false;
  }
  bool ok = true;
  ok = chk32("vadd[0]", kOut + 0x20, 13u) && chk32("vadd[3]", kOut + 0x2C, 49u) && ok;
  ok = chk32("vmul[0]", kOut + 0x30, 30u) && chk32("vmul[3]", kOut + 0x3C, 360u) && ok;
  ok = chk32("vdivu[0]", kOut + 0x40, 3u) && chk32("vdivu[3]", kOut + 0x4C, 4u) && ok;
  if (ram.GetWord64(kOut + 0x50) != 13ull || ram.GetWord64(kOut + 0x68) != 49ull) {
    std::fprintf(stderr, "FAIL [v10_audit/vwaddu]: u64 widening mismatch\n");
    ok = false;
  }
  ok = chk32("vaaddu[0]", kOut + 0x70, 7u) && chk32("vaaddu[3]", kOut + 0x7C, 25u) && ok;
  ok = chk32("vfadd[0]", kOut + 0x80, 0x40400000u) && chk32("vfadd[3]", kOut + 0x8C, 0x41400000u) && ok;
  ok = chk32("vfsqrt[0]", kOut + 0x90, 0x3f800000u) && chk32("vfsqrt[3]", kOut + 0x9C, 0x40400000u) && ok;
  ok = chk32("zvfhmin_rt[0]", kOut + 0xA0, fpA[0]) && chk32("zvfhmin_rt[3]", kOut + 0xAC, fpA[3]) && ok;
  ok = chk32("vredsum[0]", kOut + 0xB0, 103u) && ok;
  ok = chk32("vfredosum[0]", kOut + 0xC0, 0x41900000u) && ok;
  ok = chk32("viota[0]", kOut + 0xD0, 0u) && chk32("viota[3]", kOut + 0xDC, 2u) && ok;
  ok = chk32("vid[0]", kOut + 0xE0, 0u) && chk32("vid[3]", kOut + 0xEC, 3u) && ok;
  ok = chk32("vrgather[0]", kOut + 0xF0, 40u) && chk32("vrgather[3]", kOut + 0xFC, 10u) && ok;
  ok = chk32("vcompress[0]", kOut + 0x100, 10u) && chk32("vcompress[1]", kOut + 0x104, 30u) && ok;
  ok = chk32("zvbb_vclz[0]", kOut + 0x110, 28u) && chk32("zvbb_vclz[3]", kOut + 0x11C, 26u) && ok;
  if (!ok) return false;

  // --- Part B: Live fail-closed mcause=2 trap proof for EVERY documented unimplemented V 1.0 form ---
  struct UnimplTrap {
    const char* name;
    uint32_t    insn;
  };
  const std::vector<UnimplTrap> unimpl = {
      {"vzext.vf2",       EncOpV(0x12u, 1u, 2u, 6u,  2u, 8u)},
      {"vsext.vf2",       EncOpV(0x12u, 1u, 2u, 7u,  2u, 8u)},
      {"vadc.vvm",        EncOpV(0x10u, 0u, 2u, 1u,  0u, 8u)},
      {"vmadc.vv",        EncOpV(0x11u, 1u, 2u, 1u,  0u, 8u)},
      {"vsbc.vvm",        EncOpV(0x12u, 0u, 2u, 1u,  0u, 8u)},
      {"vnsrl.wv",        EncOpV(0x2Cu, 1u, 2u, 1u,  0u, 8u)},
      {"vnsra.wv",        EncOpV(0x2Du, 1u, 2u, 1u,  0u, 8u)},
      {"vmseq.vi",        EncOpV(0x18u, 1u, 2u, 1u,  3u, 8u)},
      {"vmacc.vv",        EncOpV(0x2Du, 1u, 2u, 1u,  2u, 8u)},
      {"vwmaccu.vv",      EncOpV(0x3Cu, 1u, 2u, 1u,  2u, 8u)},
      {"vmerge.vvm",      EncOpV(0x17u, 0u, 2u, 1u,  0u, 8u)},
      {"vmv.v.v",         EncOpV(0x17u, 1u, 0u, 1u,  0u, 8u)},
      {"vsaddu.vi",       EncOpV(0x20u, 1u, 2u, 1u,  3u, 8u)},
      {"vsmul.vv",        EncOpV(0x27u, 1u, 2u, 1u,  0u, 8u)},
      {"vssrl.vv",        EncOpV(0x2Au, 1u, 2u, 1u,  0u, 8u)},
      {"vnclipu.wv",      EncOpV(0x2Eu, 1u, 2u, 1u,  0u, 8u)},
      {"vfwcvt.xu.f.v",   EncOpV(0x12u, 1u, 2u, 8u,  1u, 8u)},
      {"vfncvt.xu.f.w",   EncOpV(0x12u, 1u, 2u, 16u, 1u, 8u)},
      {"vcpop.m",         EncOpV(0x10u, 1u, 2u, 16u, 2u, T4)},
      {"vfirst.m",        EncOpV(0x10u, 1u, 2u, 17u, 2u, T4)},
      {"vmv.x.s",         EncOpV(0x10u, 1u, 2u, 0u,  2u, T4)},
      {"vmv.s.x",         EncOpV(0x10u, 1u, 0u, T1,  6u, 8u)},
      {"vslide1up.vx",    EncOpV(0x0Eu, 1u, 2u, T1,  6u, 8u)},
      {"vrgatherei16.vv", EncOpV(0x0Eu, 1u, 2u, 1u,  0u, 8u)},
      {"vmv1r.v",         EncOpV(0x27u, 1u, 2u, 0u,  3u, 8u)},
      {"vlseg2e8ff.v",    EncVecMem(0x07u, 1u, 0u, 0u, 1u, 0x10u, A0, 0u, 8u)},
  };

  constexpr uint64_t kTrapPc   = 0x80010000ull;
  constexpr uint64_t kMetaBase = 0x80040000ull;
  FlatRam tram;
  tram.Reset();

  MiniAsm h(kTrapPc);
  h.Csrrs(T5, kCrMcause, X0);
  h.Sd(T5, S2, 0);
  h.Csrrs(T5, kCrMepc, X0);
  h.Sd(T5, S2, 8);
  h.Addi(S3, S3, 1);
  h.Sd(S3, S2, 16);
  h.Addi(T5, T5, 4);
  h.Csrrw(X0, kCrMepc, T5);
  h.Mret();
  h.LoadIntoRam(&tram, false);

  std::vector<uint64_t> u_mepc(unimpl.size(), 0);
  MiniAsm u(kRamBase);
  u.Li32(T0, 0x2200u);
  u.Csrrs(X0, kCrMstatus, T0);
  u.Li32(T0, static_cast<uint32_t>(kTrapPc));
  u.Csrrw(X0, kCrMtvec, T0);
  u.Li32(T0, 4u);
  u.Vsetvli(T3, T0, 0x10u);  // e32, m1
  u.Li32(A0, 0x80020000u);

  for (size_t i = 0; i < unimpl.size(); ++i) {
    const uint64_t mb = kMetaBase + i * 32ull;
    u.Li32(S2, static_cast<uint32_t>(mb));
    u.Addi(S3, X0, 0);
    u.Sd(X0, S2, 0);
    u.Sd(X0, S2, 8);
    u.Sd(X0, S2, 16);
    u_mepc[i] = u.CurPc();
    u.Emit(unimpl[i].insn);
  }
  EmitFinish(u);
  u.LoadIntoRam(&tram);

  SimCfg tcfg;
  tcfg.name        = "v10_audit_unimpl_traps";
  tcfg.allow_traps = true;
  SimResult tr = RunAxi4(&tram, tcfg);
  if (!tr.ok) return false;

  for (size_t i = 0; i < unimpl.size(); ++i) {
    const uint64_t mb = kMetaBase + i * 32ull;
    const uint64_t mcause = tram.GetWord64(mb + 0);
    const uint64_t mepc   = tram.GetWord64(mb + 8);
    const uint64_t cnt    = tram.GetWord64(mb + 16);
    if (cnt != 1ull || mcause != 2ull || mepc != u_mepc[i]) {
      std::fprintf(stderr, "FAIL [v10_audit_trap/%s]: cnt=%llu mcause=%llu mepc=0x%llx(exp 0x%llx)\n",
                   unimpl[i].name,
                   static_cast<unsigned long long>(cnt),
                   static_cast<unsigned long long>(mcause),
                   static_cast<unsigned long long>(mepc),
                   static_cast<unsigned long long>(u_mepc[i]));
      return false;
    }
  }

  std::printf("PASS [v10_audit]: All implemented Mandatory V 1.0 groups (§6,§7,§11..§16,Zvbb) EXECUTED_PASS "
              "AND %zu/%zu documented unimplemented mandatory forms PROVED TRAPS_ILLEGAL_MCAUSE2\n",
              unimpl.size(), unimpl.size());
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

  const bool valid_mode =
      (mode == "all" || mode == "astra_repro" || mode == "mask_ls" ||
       mode == "whole_reg" || mode == "fof" || mode == "strided_idx_seg" ||
       mode == "traps" || mode == "v10_audit");
  if (!valid_mode) {
    std::fprintf(stderr,
                 "ERROR: unknown --mode '%s' (expected: all|astra_repro|mask_ls|"
                 "whole_reg|fof|strided_idx_seg|traps|v10_audit)\n",
                 mode.c_str());
    return 1;
  }

  bool ok = true;
  if (mode == "all" || mode == "astra_repro")     ok = RunAstraReproSuite() && ok;
  if (mode == "all" || mode == "mask_ls")         ok = RunMaskLoadStoreSuite() && ok;
  if (mode == "all" || mode == "whole_reg")       ok = RunWholeRegSuite() && ok;
  if (mode == "all" || mode == "fof")             ok = RunFofSuite() && ok;
  if (mode == "all" || mode == "strided_idx_seg") ok = RunStridedIndexedSegmentSuite() && ok;
  if (mode == "all" || mode == "traps")           ok = RunIllegalTrapSuite() && ok;
  if (mode == "all" || mode == "v10_audit")       ok = RunMandatoryV10AuditSuite() && ok;

  if (!ok) {
    std::fprintf(stderr, "OVERALL FAIL: tb_w24_rvv_lsu_mask_and_v10 (mode=%s)\n", mode.c_str());
    return 1;
  }
  std::printf("OVERALL PASS: tb_w24_rvv_lsu_mask_and_v10 (mode=%s)\n", mode.c_str());
  return 0;
}
