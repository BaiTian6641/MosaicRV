// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w24_prod_tile_l0_16macro.cpp -- Live RV64 Software R/W, Coherence &
// CoreMark Regression directly on `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`,
// `ENABLE_TILE_L0=1`) compiled WITH unmodified official vendor
// `ics55_ecos_sram_*.v` timing models (`USE_ICS55_HARD_SRAM=1`: 16x Tile-L0 +
// 20x L1I + 80x L1D = 116 real hard SRAM macros) vs behavioral reference
// (`USE_ICS55_HARD_SRAM=0`).
//
// Proves:
//   1. Custom RV64 Tile-L0/L1D/L1I software kernel exercising ALL 4 banks x
//      4 slices = ALL 16 `ics55_ecos_sram_64x128_m4` macros:
//        - Cold miss fills across all 4 banks & all 8 64b words/line
//        - Hot repeated loads hitting Tile-L0 (`o_unconv_l0_hit_cnt > 0`)
//        - Partial SB/SH/SW/SD store-update-on-hit + immediate reload
//        - 5-way capacity evictions across all 4 banks (4-way + evictor)
//        - Coherence invalidations: AMOADD.D, FENCE, FENCE.I, and live
//          external snoop line-inv + inv-all (`o_unconv_l0_inv_cnt > 0`)
//   2. `cache_en_i = 0` bypass run (bit-exact software result, 0 L0 hits)
//   3. Fixed benchmark ELF (`tests/benchmarks/elf/coremark_perf_rva23.elf`)
//      matching all 4 golden signature words with live Tile-L0 hits active!
// ============================================================================

#include <verilated.h>

#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#include "Vw4_chimera_mpu_top.h"
#include "Vw4_chimera_mpu_top___024root.h"
#include "tb_w4_common.h"

namespace {

using w4_tb::FlatRam;
using w4_tb::MiniAsm;

constexpr uint64_t kDataBase   = 0x80020000ULL;  // 32 contiguous 64B lines (4 banks x 8 sets)
constexpr uint64_t kEvictBase  = 0x80030000ULL;  // 5-way 4 KiB-strided eviction region
constexpr uint64_t kAmoAddr    = 0x80020000ULL;  // Bank 0 line 0
constexpr uint64_t kSnoopAddr  = 0x80020040ULL;  // Bank 1 line 0
constexpr uint64_t kSnoopAllA  = 0x80020080ULL;  // Bank 2 line 0
constexpr uint64_t kGoldenBase = w4_tb::kFrame;  // 0x80002000

constexpr uint64_t kDbSnoopLine = 0x1111ULL;
constexpr uint64_t kDbSnoopAll  = 0x2222ULL;

constexpr uint64_t kExtSnoopVal1 = 0xDEADBEEFCAFE0123ULL;
constexpr uint64_t kExtSnoopVal2 = 0xFEEDFACE1234ABCDULL;

inline uint64_t InitPattern(uint32_t line_idx, uint32_t word_idx) {
  return (static_cast<uint64_t>(line_idx) << 32) ^
         (static_cast<uint64_t>(word_idx) * 0x1111222233334445ULL) ^
         0xA55AC33C13579BDFULL;
}

// Local ISA helpers complementing MiniAsm
inline void EmitSb(MiniAsm& a, uint32_t rs2, uint32_t rs1, int32_t imm) {
  a.Emit(MiniAsm::S(imm, rs2, rs1, 0, 0x23));
}
inline void EmitSh(MiniAsm& a, uint32_t rs2, uint32_t rs1, int32_t imm) {
  a.Emit(MiniAsm::S(imm, rs2, rs1, 1, 0x23));
}
inline void EmitSw(MiniAsm& a, uint32_t rs2, uint32_t rs1, int32_t imm) {
  a.Emit(MiniAsm::S(imm, rs2, rs1, 2, 0x23));
}
inline void EmitLbu(MiniAsm& a, uint32_t rd, uint32_t rs1, int32_t imm) {
  a.Emit(MiniAsm::I(imm, rs1, 4, rd, 0x03));
}
inline void EmitLhu(MiniAsm& a, uint32_t rd, uint32_t rs1, int32_t imm) {
  a.Emit(MiniAsm::I(imm, rs1, 5, rd, 0x03));
}
inline void EmitLwu(MiniAsm& a, uint32_t rd, uint32_t rs1, int32_t imm) {
  a.Emit(MiniAsm::I(imm, rs1, 6, rd, 0x03));
}
inline void EmitXor(MiniAsm& a, uint32_t rd, uint32_t rs1, uint32_t rs2) {
  a.Emit(MiniAsm::R(0x00, rs2, rs1, 4, rd, 0x33));
}
inline void EmitBltu(MiniAsm& a, uint32_t rs1, uint32_t rs2, int32_t imm) {
  a.Emit(MiniAsm::B(imm, rs2, rs1, 6));
}

struct RunSummary {
  bool     ok = false;
  uint64_t cycles = 0;
  uint32_t commits = 0;
  uint64_t tohost = 0;
  uint32_t l0_hits = 0;
  uint32_t l0_invs = 0;
  uint64_t frame[16] = {};
  uint64_t sig[4] = {};
};

struct ImBeat {
  uint64_t rdata = 0;
  uint8_t  id = 0;
  uint8_t  ep = 0;
  uint8_t  len = 4;
  bool     fault = false;
};

struct DmBeat {
  uint64_t rdata = 0;
  bool     fault = false;
};

class ProdTopRunner {
 public:
  explicit ProdTopRunner(int argc, char** argv)
      : ctx_(std::make_unique<VerilatedContext>()),
        dut_(std::make_unique<Vw4_chimera_mpu_top>(ctx_.get())) {
    ctx_->commandArgs(argc, argv);
  }

  void Advance(uint64_t delta) {
    uint64_t target = ctx_->time() + delta;
    while (dut_->eventsPending()) {
      uint64_t nxt = dut_->nextTimeSlot();
      if (nxt > target) break;
      ctx_->time(nxt);
      dut_->eval();
    }
    ctx_->time(target);
    dut_->eval();
  }

  void Reset(bool cache_en) {
    im_q_.clear();
    dm_q_.clear();
    cycles_ = 0;
    snoop_pulse_cycles_ = 0;
    snoop_pulse_all_ = false;
    snoop_pulse_pa_ = 0;

    dut_->clk_i = 0;
    dut_->rst_ni = 0;
    dut_->cache_en_i = cache_en ? 1 : 0;
    dut_->fab_dyn_i = 1;
    dut_->fab_sched_mode_i = 0;
    dut_->fe_bpu_en_i = 1;
    dut_->fe_fast_fetch_en_i = 1;
    dut_->ztso_force_en_i = 0;
    dut_->imem_req_ready_i = 0;
    dut_->imem_rsp_valid_i = 0;
    dut_->imem_rsp_rdata_i = 0;
    dut_->imem_rsp_fault_i = 0;
    dut_->imem_rsp_id_i = 0;
    dut_->imem_rsp_epoch_i = 0;
    dut_->imem_rsp_len_i = 4;
    dut_->dmem_req_ready_i = 0;
    dut_->dmem_rsp_valid_i = 0;
    dut_->dmem_rsp_rdata_i = 0;
    dut_->dmem_rsp_fault_i = 0;
    dut_->snoop_inv_valid_i = 0;
    dut_->snoop_inv_all_i = 0;
    dut_->snoop_inv_pa_i = 0;
    dut_->irq_msip_i = 0;
    dut_->irq_mtip_i = 0;
    dut_->irq_meip_i = 0;
    dut_->irq_seip_i = 0;
    dut_->mtime_i = 0;
    dut_->pg16k_en_i = 0;
    dut_->chimera_inj_en_i = 0;
    dut_->chimera_inj_valid_i = 0;
    dut_->chimera_inj_count_i = 0;
    std::memset(&dut_->chimera_inj_pc_i, 0, sizeof(dut_->chimera_inj_pc_i));
    std::memset(&dut_->chimera_inj_ctl_i, 0, sizeof(dut_->chimera_inj_ctl_i));
    dut_->chimera_inj_len_i = 0;
    std::memset(&dut_->chimera_inj_bits_i, 0, sizeof(dut_->chimera_inj_bits_i));
    dut_->entropy_seed_i = 0;
    dut_->chimera_cfg_valid_i = 0;
    dut_->chimera_cfg_op_i = 0;
    dut_->chimera_cfg_idx_i = 0;
    dut_->chimera_cfg_subword_i = 0;
    dut_->chimera_cfg_data_i = 0;
    dut_->chimera_xcmd_valid_i = 0;
    dut_->chimera_xcmd_op_i = 0;
    dut_->chimera_xcmd_arg_i = 0;
    dut_->eval();
    Advance(200);

    for (int i = 0; i < 10; ++i) {
      dut_->rst_ni = (i >= 6) ? 1 : 0;
      dut_->clk_i = 0;
      dut_->eval();
      Advance(200);
      dut_->clk_i = 1;
      dut_->eval();
      Advance(300);
      dut_->clk_i = 0;
      dut_->eval();
      Advance(100);
    }
  }

  RunSummary RunProgram(FlatRam& ram, bool cache_en, uint64_t max_cycles,
                        bool handle_snoop_doorbell, const char* tag) {
    RunSummary res;
    Reset(cache_en);

    if (!w4_tb::VerifySkuGeometry(*dut_, tag)) {
      return res;
    }

    uint64_t drain_after_tohost = 0;
    for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
      const bool in_rst = (dut_->rst_sync_o != 0) || (dut_->rst_ni == 0);
      dut_->rst_ni             = 1;
      dut_->cache_en_i         = cache_en ? 1 : 0;
      dut_->fab_dyn_i          = 1;
      dut_->fe_bpu_en_i        = 1;
      dut_->fe_fast_fetch_en_i = 1;
      dut_->mtime_i            = 0x100000000ULL + cyc;

      const bool im_rdy = !in_rst && (im_q_.size() < 2u);
      const bool im_vld = !in_rst && !im_q_.empty();
      dut_->imem_req_ready_i = im_rdy ? 1 : 0;
      dut_->imem_rsp_valid_i = im_vld ? 1 : 0;
      dut_->imem_rsp_rdata_i = im_vld ? im_q_.front().rdata : 0;
      dut_->imem_rsp_fault_i = (im_vld && im_q_.front().fault) ? 1 : 0;
      dut_->imem_rsp_id_i    = im_vld ? im_q_.front().id : 0;
      dut_->imem_rsp_epoch_i = im_vld ? im_q_.front().ep : 0;
      dut_->imem_rsp_len_i   = im_vld ? im_q_.front().len : 4;

      const bool dm_rdy = !in_rst && (dm_q_.size() < 2u);
      const bool dm_vld = !in_rst && !dm_q_.empty();
      dut_->dmem_req_ready_i = dm_rdy ? 1 : 0;
      dut_->dmem_rsp_valid_i = dm_vld ? 1 : 0;
      dut_->dmem_rsp_rdata_i = dm_vld ? dm_q_.front().rdata : 0;
      dut_->dmem_rsp_fault_i = (dm_vld && dm_q_.front().fault) ? 1 : 0;

      if (snoop_pulse_cycles_ > 0) {
        dut_->snoop_inv_valid_i = 1;
        dut_->snoop_inv_all_i   = snoop_pulse_all_ ? 1 : 0;
        dut_->snoop_inv_pa_i    = snoop_pulse_pa_;
      } else {
        dut_->snoop_inv_valid_i = 0;
        dut_->snoop_inv_all_i   = 0;
        dut_->snoop_inv_pa_i    = 0;
      }

      dut_->clk_i = 0;
      dut_->eval();
      Advance(200);

      const bool     im_rsp_fire = im_vld && dut_->imem_rsp_ready_o;
      const bool     im_req_fire = im_rdy && dut_->imem_req_valid_o;
      const uint64_t im_addr     = dut_->imem_req_addr_o;
      const uint8_t  im_id       = dut_->imem_req_id_o;
      const uint8_t  im_ep       = dut_->imem_req_epoch_o;
      const uint8_t  im_sz       = dut_->imem_req_size_o;

      const bool     dm_rsp_fire = dm_vld && dut_->dmem_rsp_ready_o;
      const bool     dm_req_fire = dm_rdy && dut_->dmem_req_valid_o;
      const bool     dm_we       = dut_->dmem_req_we_o;
      const uint64_t dm_addr     = dut_->dmem_req_addr_o;
      const uint8_t  dm_strb     = dut_->dmem_req_wstrb_o;
      const uint64_t dm_wdat     = dut_->dmem_req_wdata_o;

      dut_->clk_i = 1;
      dut_->eval();
      // Advance > Trcqx (77.4ps) so unmodified official ics55_ecos_sram_*.v
      // outputs settle completely on every clock edge!
      Advance(300);

      dut_->clk_i = 0;
      dut_->eval();
      Advance(100);
      ++cycles_;

      if (snoop_pulse_cycles_ > 0) {
        --snoop_pulse_cycles_;
      }

      if (!in_rst) {
        if (dut_->trap_valid_o) {
          std::fprintf(stderr,
                       "FAIL [%s]: unexpected trap cyc=%" PRIu64
                       " cause=0x%" PRIx64 " epc=0x%" PRIx64 " tval=0x%" PRIx64 "\n",
                       tag, cycles_, static_cast<uint64_t>(dut_->trap_cause_o),
                       static_cast<uint64_t>(dut_->trap_epc_o),
                       static_cast<uint64_t>(dut_->trap_tval_o));
          return res;
        }

        if (im_rsp_fire) im_q_.pop_front();
        if (im_req_fire) {
          ImBeat b;
          bool f0 = false, f1 = false;
          if (im_sz >= 3u) {
            b.rdata = ram.Read64Aligned(im_addr & ~7ULL, &f0);
            b.len = 4;
            b.fault = f0;
          } else {
            const uint64_t word = ram.Read64Aligned(im_addr & ~7ULL, &f0);
            const uint64_t off  = im_addr & 7ULL;
            uint64_t shifted = word >> (off * 8ULL);
            if (off >= 5ULL) {
              const uint64_t hi = ram.Read64Aligned((im_addr & ~7ULL) + 8ULL, &f1);
              const uint64_t keep_bits = (8ULL - off) * 8ULL;
              const uint64_t mask = (1ULL << keep_bits) - 1ULL;
              shifted = (shifted & mask) | (hi << keep_bits);
            }
            b.rdata = shifted;
            b.len = ((shifted & 3ULL) == 3ULL) ? 4 : 2;
            b.fault = f0 || f1;
          }
          b.id = im_id;
          b.ep = im_ep;
          im_q_.push_back(b);
        }

        if (dm_rsp_fire) dm_q_.pop_front();
        if (dm_req_fire) {
          DmBeat b;
          const uint64_t aligned = dm_addr & ~7ULL;
          bool f = false;
          const uint64_t oldv = ram.Read64Aligned(aligned, &f);
          if (dm_we) {
            const bool okw = ram.Write64Strobe(aligned, dm_wdat, dm_strb);
            b.rdata = oldv;
            b.fault = !okw;
          } else {
            b.rdata = oldv;
            b.fault = f;
          }
          dm_q_.push_back(b);
        }

        if (handle_snoop_doorbell && ram.doorbell_written()) {
          const uint64_t val = ram.doorbell_val();
          ram.ClearDoorbellFlag();
          if (val == kDbSnoopLine) {
            // Simulate peer-hart coherent write to kSnoopAddr + snoop line inv!
            ram.PutWord64(kSnoopAddr, kExtSnoopVal1);
            snoop_pulse_cycles_ = 2;
            snoop_pulse_all_    = false;
            snoop_pulse_pa_     = kSnoopAddr;
          } else if (val == kDbSnoopAll) {
            // Simulate peer-hart coherent write to kSnoopAllA + snoop inv-all!
            ram.PutWord64(kSnoopAllA, kExtSnoopVal2);
            snoop_pulse_cycles_ = 2;
            snoop_pulse_all_    = true;
            snoop_pulse_pa_     = 0;
          }
        }

        if (ram.tohost_written()) {
          if (drain_after_tohost == 0) drain_after_tohost = 24;
          else if (--drain_after_tohost == 0) {
            res.ok      = true;
            res.cycles  = cycles_;
            res.commits = dut_->commit_ctr_o;
            res.tohost  = ram.tohost_val();
            res.l0_hits = dut_->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__o_unconv_l0_hit_cnt;
            res.l0_invs = dut_->rootp->w4_chimera_mpu_top__DOT__u_core__DOT__o_unconv_l0_inv_cnt;
            for (int i = 0; i < 16; ++i) res.frame[i] = ram.GetWord64(kGoldenBase + i * 8ULL);
            for (int i = 0; i < 4; ++i)  res.sig[i]   = ram.GetWord64(w4_tb::kSigBase + i * 8ULL);
            return res;
          }
        }
      }
    }

    std::fprintf(stderr, "FAIL [%s]: timeout after %" PRIu64 " cycles (pc=0x%" PRIx64 " commits=%u)\n",
                 tag, max_cycles, static_cast<uint64_t>(dut_->arch_pc_o), dut_->commit_ctr_o);
    return res;
  }

 private:
  std::unique_ptr<VerilatedContext>    ctx_;
  std::unique_ptr<Vw4_chimera_mpu_top> dut_;
  std::deque<ImBeat> im_q_;
  std::deque<DmBeat> dm_q_;
  uint64_t cycles_ = 0;
  int      snoop_pulse_cycles_ = 0;
  bool     snoop_pulse_all_ = false;
  uint64_t snoop_pulse_pa_ = 0;
};

// Build comprehensive RV64 kernel exercising ALL 16 Tile-L0 macros (4 banks x 4 slices),
// partial SB/SH/SW/SD store-update-on-hit, 5-way capacity evictions, AMOADD.D,
// FENCE / FENCE.I, and external snoop line-inv + inv-all!
void BuildTileL0Kernel(FlatRam& ram, uint64_t exp_frame[16]) {
  ram.Reset();
  std::memset(exp_frame, 0, sizeof(uint64_t) * 16);

  // Initialize 32 contiguous 64B lines (4 banks x 8 sets x 8 words = 256 words)
  uint64_t ref_sum = 0;
  uint64_t ref_xor = 0;
  for (uint32_t line = 0; line < 32; ++line) {
    for (uint32_t w = 0; w < 8; ++w) {
      uint64_t val = InitPattern(line, w);
      ram.PutWord64(kDataBase + static_cast<uint64_t>(line) * 64ULL + w * 8ULL, val);
      ref_sum += val;
      ref_xor ^= val;
    }
  }

  // Initialize 5-way 4 KiB-strided eviction lines across all 4 banks (20 lines)
  uint64_t ref_evict_sum = 0;
  for (uint32_t b = 0; b < 4; ++b) {
    for (uint32_t way = 0; way < 5; ++way) {
      uint64_t addr = kEvictBase + static_cast<uint64_t>(way) * 0x1000ULL + b * 64ULL;
      uint64_t v0   = 0xE000000000000000ULL | (static_cast<uint64_t>(b) << 16) | (way * 0x111ULL + 1ULL);
      uint64_t v1   = v0 ^ 0x55AA55AA55AA55AAULL;
      ram.PutWord64(addr + 0,  v0);
      ram.PutWord64(addr + 24, v1);
      ref_evict_sum += (v0 + v1);
    }
  }

  MiniAsm a(w4_tb::kRamBase);
  using namespace w4_tb;

  // s0 = kGoldenBase (0x80002000)
  a.Li32(S0, static_cast<uint32_t>(kGoldenBase));

  // ------------------------------------------------------------------
  // Phase A & B: Pass 1 (cold fill all 4 banks x 4 slices = 16 macros)
  //              Pass 2 (hot Tile-L0 hits across all 16 macros)
  //              Pass 3 (hot Tile-L0 hits across all 16 macros again)
  // ------------------------------------------------------------------
  for (int pass = 0; pass < 3; ++pass) {
    a.Li32(A0, static_cast<uint32_t>(kDataBase));
    a.Li32(A1, static_cast<uint32_t>(kDataBase + 32 * 64));
    a.Addi(T0, X0, 0);  // sum
    a.Addi(T1, X0, 0);  // xor
    uint64_t loop_pc = a.CurPc();
    // Unroll all 8 words of each 64B line so all 4 128-bit slices fire cleanly
    for (int w = 0; w < 8; ++w) {
      a.Ld(T2, A0, w * 8);
      a.Add(T0, T0, T2);
      EmitXor(a, T1, T1, T2);
    }
    a.Addi(A0, A0, 64);
    int32_t br_off = static_cast<int32_t>(loop_pc - a.CurPc());
    EmitBltu(a, A0, A1, br_off);
    a.Sd(T0, S0, (pass * 2 + 0) * 8);
    a.Sd(T1, S0, (pass * 2 + 1) * 8);
  }
  for (int pass = 0; pass < 3; ++pass) {
    exp_frame[pass * 2 + 0] = ref_sum;
    exp_frame[pass * 2 + 1] = ref_xor;
  }

  // ------------------------------------------------------------------
  // Phase C: Partial SB / SH / SW / SD store-update-on-hit across ALL
  //          4 banks (offsets 0, 64, 128, 192) & ALL 4 slices (0,16,32,48)
  // ------------------------------------------------------------------
  uint64_t b0_w0 = InitPattern(4, 0);  // line 4 = bank 0, set 1 (slice 0)
  uint64_t b1_w2 = InitPattern(5, 2);  // line 5 = bank 1, set 1 (slice 1)
  uint64_t b2_w4 = InitPattern(6, 4);  // line 6 = bank 2, set 1 (slice 2)
  uint64_t b3_w6 = InitPattern(7, 6);  // line 7 = bank 3, set 1 (slice 3)

  // Bank 0 slice 0 (line 4, off +3): SB 0x7E
  a.Li32(A0, static_cast<uint32_t>(kDataBase + 4 * 64));
  a.Addi(T0, X0, 0x7E);
  EmitSb(a, T0, A0, 3);
  a.Ld(T1, A0, 0);
  a.Sd(T1, S0, 6 * 8);
  b0_w0 = (b0_w0 & ~(0xFFULL << 24)) | (0x7EULL << 24);
  exp_frame[6] = b0_w0;

  // Bank 1 slice 1 (line 5, off +18 = word 2 bytes [3:2]): SH 0x4321
  a.Li32(A0, static_cast<uint32_t>(kDataBase + 5 * 64));
  a.Li32(T0, 0x4321);
  EmitSh(a, T0, A0, 18);
  a.Ld(T1, A0, 16);
  a.Sd(T1, S0, 7 * 8);
  b1_w2 = (b1_w2 & ~(0xFFFFULL << 16)) | (0x4321ULL << 16);
  exp_frame[7] = b1_w2;

  // Bank 2 slice 2 (line 6, off +36 = word 4 bytes [7:4]): SW 0x89ABCDEF
  a.Li32(A0, static_cast<uint32_t>(kDataBase + 6 * 64));
  a.Li32(T0, 0x89ABCDEFU);
  EmitSw(a, T0, A0, 36);
  a.Ld(T1, A0, 32);
  a.Sd(T1, S0, 8 * 8);
  b2_w4 = (b2_w4 & 0x00000000FFFFFFFFULL) | (0x89ABCDEFULL << 32);
  exp_frame[8] = b2_w4;

  // Bank 3 slice 3 (line 7, off +48 = word 6): SD full 64-bit + LBU/LHU/LWU checks
  constexpr uint64_t kFull64 = 0x123456789ABCDEF0ULL;
  a.Li32(A0, static_cast<uint32_t>(kDataBase + 7 * 64));
  a.Li64(T0, kFull64, T6);
  a.Sd(T0, A0, 48);
  a.Ld(T1, A0, 48);
  a.Sd(T1, S0, 9 * 8);
  exp_frame[9] = kFull64;
  (void)b3_w6;

  // Sub-word reload verification (LBU + LHU + LWU combined)
  EmitLbu(a, T2, A0, 53);  // byte 5 of kFull64 = 0x56
  EmitLhu(a, T3, A0, 50);  // bytes [3:2] = 0x9ABC
  EmitLwu(a, T4, A0, 48);  // bytes [3:0] = 0x9ABCDEF0
  a.Slli(T2, T2, 48);
  a.Slli(T3, T3, 32);
  a.Or(T4, T4, T3);
  a.Or(T4, T4, T2);
  a.Sd(T4, S0, 10 * 8);
  exp_frame[10] = (0x56ULL << 48) | (0x9ABCULL << 32) | 0x9ABCDEF0ULL;

  // ------------------------------------------------------------------
  // Phase D: 5-way capacity eviction across ALL 4 banks (4 ways + 1 evictor)
  //          Re-read all 20 lines in reverse order to force evictions & refills
  // ------------------------------------------------------------------
  a.Addi(T0, X0, 0);
  for (uint32_t pass = 0; pass < 2; ++pass) {
    for (uint32_t way = 0; way < 5; ++way) {
      uint32_t widx = (pass == 0) ? way : (4 - way);
      a.Li32(A0, static_cast<uint32_t>(kEvictBase + static_cast<uint64_t>(widx) * 0x1000ULL));
      for (uint32_t b = 0; b < 4; ++b) {
        a.Ld(T1, A0, static_cast<int32_t>(b * 64 + 0));
        a.Ld(T2, A0, static_cast<int32_t>(b * 64 + 24));
        a.Add(T0, T0, T1);
        a.Add(T0, T0, T2);
      }
    }
  }
  a.Sd(T0, S0, 11 * 8);
  exp_frame[11] = ref_evict_sum * 2ULL;

  // ------------------------------------------------------------------
  // Phase E1: AMOADD.D on hot Tile-L0 line (kAmoAddr = bank 0 line 0)
  // ------------------------------------------------------------------
  a.Li32(A0, static_cast<uint32_t>(kAmoAddr));
  a.Ld(T0, A0, 0);           // warm line in Tile-L0
  a.Addi(T1, X0, 0x55);
  a.AmoOp(0x00, F3_D, 1, 1, T2, T1, A0);  // amoadd.d.aqrl t2, t1, (a0)
  a.Fence();
  a.Ld(T3, A0, 0);           // must NOT see stale Tile-L0 value!
  a.Sd(T2, S0, 12 * 8);
  a.Sd(T3, S0, 13 * 8);
  exp_frame[12] = InitPattern(0, 0);
  exp_frame[13] = InitPattern(0, 0) + 0x55ULL;

  // ------------------------------------------------------------------
  // Phase E2: External snoop line-invalidate on hot bank 1 line (kSnoopAddr)
  //           Use AMOSWAP.D to ring kIrqDoorbell straight to RAM without
  //           flushing kSnoopAddr out of Tile-L0/L1D!
  // ------------------------------------------------------------------
  a.Li32(A0, static_cast<uint32_t>(kSnoopAddr));
  a.Ld(T0, A0, 0);           // warm in Tile-L0
  a.Li32(A1, static_cast<uint32_t>(w4_tb::kIrqDoorbell));
  a.Li32(T1, static_cast<uint32_t>(kDbSnoopLine));
  a.AmoOp(0x01, F3_D, 1, 1, X0, T1, A1);  // uncached doorbell -> TB updates RAM + pulses snoop_inv_valid_i
  for (int i = 0; i < 16; ++i) a.Nop();
  a.Ld(T2, A0, 0);           // MUST fetch updated kExtSnoopVal1!
  a.Sd(T2, S0, 14 * 8);
  exp_frame[14] = kExtSnoopVal1;

  // ------------------------------------------------------------------
  // Phase E3: External snoop inv-all on hot bank 2 line (kSnoopAllA)
  // ------------------------------------------------------------------
  a.Li32(A0, static_cast<uint32_t>(kSnoopAllA));
  a.Ld(T0, A0, 0);           // warm in Tile-L0
  a.Li32(T1, static_cast<uint32_t>(kDbSnoopAll));
  a.AmoOp(0x01, F3_D, 1, 1, X0, T1, A1);  // uncached doorbell -> TB updates RAM + pulses snoop_inv_all_i
  for (int i = 0; i < 16; ++i) a.Nop();
  a.Ld(T2, A0, 0);           // MUST fetch updated kExtSnoopVal2!
  a.Sd(T2, S0, 15 * 8);
  exp_frame[15] = kExtSnoopVal2;

  // Flush dirty L1D golden frame cleanly to RAM and signal kToHost = 1
  a.Fence();
  a.FenceI();
  a.Li32(A2, static_cast<uint32_t>(w4_tb::kToHost));
  a.Addi(T0, X0, 1);
  a.Sd(T0, A2, 0);
  a.Fence();
  a.FenceI();
  a.JalSelf();

  a.LoadIntoRam(&ram);
}

}  // namespace

int main(int argc, char** argv) {
  std::string mode = "kernel";
  std::string elf_path;
  std::string out_json;
  bool cache_en = true;
  uint64_t max_cycles = 300000;

  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--mode") == 0 && i + 1 < argc) mode = argv[++i];
    else if (std::strcmp(argv[i], "--elf") == 0 && i + 1 < argc) elf_path = argv[++i];
    else if (std::strcmp(argv[i], "--out") == 0 && i + 1 < argc) out_json = argv[++i];
    else if (std::strcmp(argv[i], "--cache-en") == 0 && i + 1 < argc) cache_en = (std::atoi(argv[++i]) != 0);
    else if (std::strcmp(argv[i], "--max-cycles") == 0 && i + 1 < argc) max_cycles = std::strtoull(argv[++i], nullptr, 0);
  }

  ProdTopRunner runner(argc, argv);
  FlatRam ram;
  RunSummary res;
  int fails = 0;

  if (mode == "kernel") {
    uint64_t exp_frame[16] = {};
    BuildTileL0Kernel(ram, exp_frame);
    res = runner.RunProgram(ram, cache_en, max_cycles, /*handle_snoop_doorbell=*/true,
                            cache_en ? "tile_l0_16macro_kernel" : "tile_l0_bypass_kernel");
    if (!res.ok || res.tohost != 1ULL) {
      std::fprintf(stderr, "FAIL [kernel cache_en=%d]: ok=%d tohost=0x%" PRIx64 "\n",
                   cache_en ? 1 : 0, res.ok ? 1 : 0, res.tohost);
      ++fails;
    }
    for (int i = 0; i < 16; ++i) {
      if (res.frame[i] != exp_frame[i]) {
        std::fprintf(stderr,
                     "FAIL [kernel cache_en=%d]: frame[%d] got=0x%016" PRIx64
                     " exp=0x%016" PRIx64 "\n",
                     cache_en ? 1 : 0, i, res.frame[i], exp_frame[i]);
        ++fails;
      }
    }
    if (cache_en) {
      if (res.l0_hits == 0) {
        std::fprintf(stderr, "FAIL [kernel]: expected live Tile-L0 hits > 0, got 0\n");
        ++fails;
      }
      if (res.l0_invs == 0) {
        std::fprintf(stderr, "FAIL [kernel]: expected live Tile-L0 invalidations > 0, got 0\n");
        ++fails;
      }
    } else {
      if (res.l0_hits != 0) {
        std::fprintf(stderr, "FAIL [bypass]: expected Tile-L0 hits == 0 with cache_en=0, got %u\n",
                     res.l0_hits);
        ++fails;
      }
    }
    std::printf("PROD_TILE_L0_KERNEL cache_en=%d ok=%d fails=%d cycles=%" PRIu64
                " commits=%u l0_hits=%u l0_invs=%u\n",
                cache_en ? 1 : 0, (fails == 0) ? 1 : 0, fails,
                res.cycles, res.commits, res.l0_hits, res.l0_invs);
  } else if (mode == "elf") {
    if (elf_path.empty() || !ram.LoadElf64(elf_path)) {
      std::fprintf(stderr, "FAIL [elf]: cannot load '%s'\n", elf_path.c_str());
      return 2;
    }
    res = runner.RunProgram(ram, cache_en, max_cycles, /*handle_snoop_doorbell=*/false, "coremark_elf");
    constexpr uint64_t kExpSig[4] = {
        0x434f524500000000ULL,
        0xe9f5e7141fd78e3aULL,
        0x0000e71400000001ULL,
        0x434f52454d41524bULL,
    };
    if (!res.ok || res.tohost != 1ULL) {
      std::fprintf(stderr, "FAIL [elf]: ok=%d tohost=0x%" PRIx64 "\n", res.ok ? 1 : 0, res.tohost);
      ++fails;
    }
    for (int i = 0; i < 4; ++i) {
      if (res.sig[i] != kExpSig[i]) {
        std::fprintf(stderr, "FAIL [elf]: sig[%d] got=0x%016" PRIx64 " exp=0x%016" PRIx64 "\n",
                     i, res.sig[i], kExpSig[i]);
        ++fails;
      }
    }
    if (cache_en && res.l0_hits == 0) {
      std::fprintf(stderr, "FAIL [elf]: expected live Tile-L0 hits > 0 on CoreMark, got 0\n");
      ++fails;
    }
    std::printf("PROD_TILE_L0_ELF elf=%s ok=%d fails=%d cycles=%" PRIu64
                " commits=%u l0_hits=%u l0_invs=%u sig0=0x%016" PRIx64 " sig1=0x%016" PRIx64
                " sig2=0x%016" PRIx64 " sig3=0x%016" PRIx64 "\n",
                elf_path.c_str(), (fails == 0) ? 1 : 0, fails, res.cycles, res.commits,
                res.l0_hits, res.l0_invs, res.sig[0], res.sig[1], res.sig[2], res.sig[3]);
  } else {
    std::fprintf(stderr, "Unknown --mode '%s'\n", mode.c_str());
    return 2;
  }

  if (!out_json.empty()) {
    std::ofstream ofs(out_json);
    ofs << "{\n"
        << "  \"mode\": \"" << mode << "\",\n"
        << "  \"cache_en\": " << (cache_en ? 1 : 0) << ",\n"
        << "  \"ok\": " << (fails == 0 ? "true" : "false") << ",\n"
        << "  \"fails\": " << fails << ",\n"
        << "  \"cycles\": " << res.cycles << ",\n"
        << "  \"commits\": " << res.commits << ",\n"
        << "  \"tohost\": \"0x" << std::hex << res.tohost << std::dec << "\",\n"
        << "  \"l0_hits\": " << res.l0_hits << ",\n"
        << "  \"l0_invs\": " << res.l0_invs << ",\n"
        << "  \"frame\": [";
    for (int i = 0; i < 16; ++i) {
      if (i) ofs << ", ";
      char buf[32];
      std::snprintf(buf, sizeof(buf), "\"0x%016" PRIx64 "\"", res.frame[i]);
      ofs << buf;
    }
    ofs << "],\n  \"sig\": [";
    for (int i = 0; i < 4; ++i) {
      if (i) ofs << ", ";
      char buf[32];
      std::snprintf(buf, sizeof(buf), "\"0x%016" PRIx64 "\"", res.sig[i]);
      ofs << buf;
    }
    ofs << "]\n}\n";
  }

  return (fails == 0) ? 0 : 1;
}
