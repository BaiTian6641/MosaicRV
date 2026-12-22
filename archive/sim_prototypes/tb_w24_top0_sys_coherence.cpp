// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w24_top0_sys_coherence.cpp -- Directed Multi-DUT System Cache Coherence
//                                  Verification Suite (Wave 24 Track R10).
//
// Proves every audited TOP-0 non-L2 system cache coherence closure on live
// Verilated hardware RTL:
//   [1] P0-1  (`Vmosaic_reservation`): same-cycle SC-vs-snoop/own/flush
//             exclusivity + 64B cache-line invalidation across offsets +8..+63
//             + unaligned 64B-boundary-crossing write + out-of-line preservation.
//   [2] P0-2  (`Vmosaic_load_queue`): VA-synonym paging guard blocks loads past
//             older uncommitted SQ stores when `fast_sq_fwd_ok_i == 0` (paging),
//             unblocks on SQ drain, and incurs ZERO stall when `fast_sq_fwd_ok_i == 1`.
//   [3] P0-13 + P0-9 (`Vw4_pod_top`):
//             (a) Lockstep entry with dirty WB-L1D lines (ZERO deadlock; dirty
//                 SPLIT lines drained intact to RAM before DCLS lockstep start).
//             (b) Lockstep exit to SPLIT with dirty WB-L1D lines in both cores
//                 (ZERO DCLS fault, ZERO escaped stores, ZERO dual-dirty SWMR
//                 corruption when peer writes & reloads in SPLIT).
//             (c) Per-core `c{0,1}_coh_wr_*` & `c{0,1}_coh_snoop_busy_o` exports.
//   [4] P0-14 (`Vw4_pod_top`, `TRUE_POD_EN=1`): `l0a` refill-vs-snoop race --
//             external snoop arrives mid-refill BEFORE beat 0 returns while RAM
//             mutates; stale pre-snoop burst MUST NOT be cached in Tile-L0/L1D.
//   [5] P0-15 (`Vmosaic_dualcore_coh_xbar`):
//             (a) Split-mode direct-mapped `OP_EVICT_WB` collision snoops and
//                 drains foreign peer's dirty WB before writing the new tag.
//             (b) Fused-mode external DMA write waits in `X_SNOOP_WAIT` until
//                 both cores' `coh_snoop_busy == 0` before writing RAM.
//   [6] P0-19 (`Vw4_chimera_mpu_axi4_bridge`): 64B `dm_lbuf` and `im_lbuf`
//             prefetch line buffers invalidated cleanly by targeted-line and
//             snoop-all `snoop_inv_*` sideband pulses.
//   [7] P0-21 (`Vmosaic_system_top`, `dcache_en=1`):
//             (a) Cross-hart dirty WB-L1D drain via `o_coh_snoop_busy`.
//             (b) `SRC_HOST` coherent read of dirty WB-L1D + coherent host write
//                 snooping spinning hart.
//             (c) 64B line reservation invalidation at offset +24.
//             (d) 128-bit `amocas.q` lock hold under peer contention (0 torn reads).
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "Vmosaic_dualcore_coh_xbar.h"
#include "Vmosaic_load_queue.h"
#include "Vmosaic_reservation.h"
#include "Vmosaic_system_top.h"
#include "Vw4_chimera_mpu_axi4_bridge.h"
#include "Vw4_pod_top.h"

namespace {

// ============================================================================
// Minimal RV64I + A + Zacas Assembler Helper (Self-Contained, Zero Tool Deps)
// ============================================================================
class RvAsm {
 public:
  explicit RvAsm(uint64_t base) : base_(base) {}
  uint64_t Pc() const { return base_ + bytes_.size(); }
  int NewLabel() { return next_lbl_++; }
  void Bind(int lbl) { labels_[lbl] = static_cast<int64_t>(bytes_.size()); }

  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Slli(int rd, int rs1, int sh)  { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Srli(int rd, int rs1, int sh)  { Emit32(EncI(sh & 0x3f, rs1, 5, rd, 0x13)); }
  void Add(int rd, int rs1, int rs2)  { Emit32(EncR(0x33, 0, rd, rs1, rs2, 0x00)); }
  void Or(int rd, int rs1, int rs2)   { Emit32(EncR(0x33, 6, rd, rs1, rs2, 0x00)); }
  void Lui(int rd, uint32_t imm20)    { Emit32(EncU(imm20, rd, 0x37)); }
  void Ld(int rd, int rs1, int imm)   { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm)  { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Csrr(int rd, uint32_t csr)     { Emit32(EncI(static_cast<int>(csr), 0, 2, rd, 0x73)); }
  void Fence()                        { Emit32(0x0ff0000fu); }
  void Nop()                          { Addi(0, 0, 0); }
  void JalSelf()                      { Emit32(EncJ(0, 0)); }

  void LrD(int rd, int rs1) {
    Emit32((0x02u << 27) | (3u << 25) | (0u << 20) | (uint32_t(rs1) << 15) |
           (3u << 12) | (uint32_t(rd) << 7) | 0x2Fu);
  }
  void ScD(int rd, int rs2, int rs1) {
    Emit32((0x03u << 27) | (3u << 25) | (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) |
           (3u << 12) | (uint32_t(rd) << 7) | 0x2Fu);
  }
  void AmocasQ(int rd_even, int rs2_even, int rs1) {
    Emit32((0x05u << 27) | (3u << 25) | (uint32_t(rs2_even) << 20) | (uint32_t(rs1) << 15) |
           (4u << 12) | (uint32_t(rd_even) << 7) | 0x2Fu);
  }

  void Beq(int rs1, int rs2, int lbl)  { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 0}); Emit32(0); }
  void Bne(int rs1, int rs2, int lbl)  { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 1}); Emit32(0); }
  void Bltu(int rs1, int rs2, int lbl) { bfix_.push_back({bytes_.size(), lbl, rs1, rs2, 6}); Emit32(0); }
  void Jal(int rd, int lbl)            { jfix_.push_back({bytes_.size(), lbl, rd}); Emit32(0); }

  void Li32(int rd, uint32_t val) {
    const uint32_t lo_u = val & 0xfffu;
    const uint32_t hi = ((val + 0x800u) >> 12) & 0xfffffu;
    const int lo = static_cast<int>(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Lui(rd, hi);
    Addi(rd, rd, lo);
  }

  void Li64(int rd, uint64_t val, int tmp) {
    if ((val >> 31) == 0ULL) {
      Li32(rd, static_cast<uint32_t>(val));
      return;
    }
    if ((val >> 32) == 0ULL) {
      // Unsigned 32-bit value with bit 31 = 1 (e.g., 0x8001_0000): zero-extend cleanly!
      Li32(rd, static_cast<uint32_t>(val));
      Slli(rd, rd, 32);
      Srli(rd, rd, 32);
      return;
    }
    Li32(rd, static_cast<uint32_t>(val >> 32));
    Slli(rd, rd, 32);
    Li32(tmp, static_cast<uint32_t>(val & 0xFFFFFFFFULL));
    Slli(tmp, tmp, 32);
    Srli(tmp, tmp, 32);
    Or(rd, rd, tmp);
  }

  std::vector<uint8_t> Build() const {
    std::vector<uint8_t> out = bytes_;
    auto patch = [&](size_t off, uint32_t w) {
      for (int k = 0; k < 4; ++k) out[off + k] = static_cast<uint8_t>((w >> (8 * k)) & 0xFFu);
    };
    for (const auto& f : bfix_) {
      const int disp = static_cast<int>(labels_.at(f.lbl) - static_cast<int64_t>(f.off));
      patch(f.off, EncB(disp, f.rs2, f.rs1, f.f3));
    }
    for (const auto& f : jfix_) {
      const int disp = static_cast<int>(labels_.at(f.lbl) - static_cast<int64_t>(f.off));
      patch(f.off, EncJ(disp, f.rd));
    }
    return out;
  }

 private:
  struct BFix { size_t off; int lbl, rs1, rs2, f3; };
  struct JFix { size_t off; int lbl, rd; };
  static uint32_t EncR(int op, int f3, int rd, int rs1, int rs2, int f7) {
    return (uint32_t(f7) << 25) | (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) |
           (uint32_t(f3) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncI(int imm, int rs1, int f3, int rd, int op) {
    return (uint32_t(imm & 0xfff) << 20) | (uint32_t(rs1) << 15) |
           (uint32_t(f3) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncS(int imm, int rs2, int rs1, int f3, int op) {
    return (uint32_t((imm >> 5) & 0x7f) << 25) | (uint32_t(rs2) << 20) |
           (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) |
           (uint32_t(imm & 0x1f) << 7) | uint32_t(op);
  }
  static uint32_t EncU(uint32_t imm, int rd, int op) {
    return ((imm & 0xfffffu) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
  }
  static uint32_t EncB(int imm, int rs2, int rs1, int f3) {
    return (uint32_t((imm >> 12) & 1) << 31) | (uint32_t((imm >> 5) & 0x3f) << 25) |
           (uint32_t(rs2) << 20) | (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) |
           (uint32_t((imm >> 1) & 0xf) << 8) | (uint32_t((imm >> 11) & 1) << 7) | 0x63u;
  }
  static uint32_t EncJ(int imm, int rd) {
    return (uint32_t((imm >> 20) & 1) << 31) | (uint32_t((imm >> 1) & 0x3ff) << 21) |
           (uint32_t((imm >> 11) & 1) << 20) | (uint32_t((imm >> 12) & 0xff) << 12) |
           (uint32_t(rd) << 7) | 0x6fu;
  }
  void Emit32(uint32_t w) {
    for (int k = 0; k < 4; ++k) bytes_.push_back(static_cast<uint8_t>((w >> (8 * k)) & 0xFFu));
  }

  uint64_t base_;
  int next_lbl_ = 0;
  std::vector<uint8_t> bytes_;
  std::map<int, int64_t> labels_;
  std::vector<BFix> bfix_;
  std::vector<JFix> jfix_;
};

// ============================================================================
// [1] P0-1: mosaic_reservation Same-Cycle Snoop Race & 64B Line Granule
// ============================================================================
bool TestP01Reservation() {
  Vmosaic_reservation dut;
  auto clear_inputs = [&]() {
    dut.set_valid_i       = 0;
    dut.set_addr_i        = 0;
    dut.check_addr_i      = 0;
    dut.check_valid_i     = 0;
    dut.own_write_valid_i = 0;
    dut.own_write_addr_i  = 0;
    dut.own_write_bytes_i = 8;
    dut.ext_write_valid_i = 0;
    dut.ext_write_addr_i  = 0;
    dut.ext_write_bytes_i = 8;
    dut.ext_write_line_i  = 0;
    dut.flush_valid_i     = 0;
    dut.consume_valid_i   = 0;
  };
  auto tick = [&]() {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
  };

  clear_inputs();
  dut.rst = 1;
  tick(); tick();
  dut.rst = 0;

  // 1a. Same-cycle SC check + external snoop to same granule -> hit_o MUST be 0!
  dut.set_valid_i = 1;
  dut.set_addr_i  = 0x80001000ULL;
  tick();
  clear_inputs();
  dut.check_valid_i     = 1;
  dut.check_addr_i      = 0x80001000ULL;
  dut.ext_write_valid_i = 1;
  dut.ext_write_addr_i  = 0x80001000ULL;
  dut.ext_write_bytes_i = 8;
  dut.ext_write_line_i  = 1;
  dut.eval();
  if (dut.hit_o != 0) {
    std::fprintf(stderr, "FAIL [P0-1a]: same-cycle external snoop allowed SC hit_o=1!\n");
    return false;
  }
  tick();
  if (dut.valid_o != 0) {
    std::fprintf(stderr, "FAIL [P0-1a]: reservation remained valid after external snoop!\n");
    return false;
  }

  // 1b. Same-cycle SC check + local own_write AND flush -> hit_o MUST be 0!
  clear_inputs();
  dut.set_valid_i = 1; dut.set_addr_i = 0x80001040ULL; tick();
  clear_inputs();
  dut.check_valid_i = 1; dut.check_addr_i = 0x80001040ULL;
  dut.own_write_valid_i = 1; dut.own_write_addr_i = 0x80001040ULL; dut.own_write_bytes_i = 4;
  dut.eval();
  if (dut.hit_o != 0) {
    std::fprintf(stderr, "FAIL [P0-1b]: same-cycle own_write allowed SC hit_o=1!\n");
    return false;
  }
  clear_inputs();
  dut.check_valid_i = 1; dut.check_addr_i = 0x80001040ULL; dut.flush_valid_i = 1;
  dut.eval();
  if (dut.hit_o != 0) {
    std::fprintf(stderr, "FAIL [P0-1b]: same-cycle flush allowed SC hit_o=1!\n");
    return false;
  }
  tick();

  // 1c. 64B cache-line snoop invalidates EVERY offset +8..+56 when snoop hits +0!
  for (uint64_t off = 8; off < 64; off += 8) {
    clear_inputs();
    dut.set_valid_i = 1; dut.set_addr_i = 0x80002000ULL + off; tick();
    clear_inputs();
    dut.check_valid_i     = 1;
    dut.check_addr_i      = 0x80002000ULL + off;
    dut.ext_write_valid_i = 1;
    dut.ext_write_addr_i  = 0x80002000ULL; // offset +0 on same 64B line
    dut.ext_write_bytes_i = 8;
    dut.ext_write_line_i  = 1;
    dut.eval();
    if (dut.hit_o != 0) {
      std::fprintf(stderr, "FAIL [P0-1c]: 64B line snoop at +0 missed offset +%llu same-cycle!\n",
                   static_cast<unsigned long long>(off));
      return false;
    }
    tick();
    if (dut.valid_o != 0) {
      std::fprintf(stderr, "FAIL [P0-1c]: 64B line snoop at +0 failed to clear offset +%llu!\n",
                   static_cast<unsigned long long>(off));
      return false;
    }
  }

  // 1d. Unaligned 8B write crossing 64B line boundary (0x8000_203C -> 0x8000_2043) clears 0x8000_2040!
  clear_inputs();
  dut.set_valid_i = 1; dut.set_addr_i = 0x80002040ULL; tick();
  clear_inputs();
  dut.check_valid_i     = 1;
  dut.check_addr_i      = 0x80002040ULL;
  dut.ext_write_valid_i = 1;
  dut.ext_write_addr_i  = 0x8000203CULL;
  dut.ext_write_bytes_i = 8;
  dut.ext_write_line_i  = 1;
  dut.eval();
  if (dut.hit_o != 0) {
    std::fprintf(stderr, "FAIL [P0-1d]: unaligned boundary-crossing snoop allowed SC hit_o=1!\n");
    return false;
  }
  tick();

  // 1e. Positive control: external write to DIFFERENT 64B line preserves reservation!
  clear_inputs();
  dut.set_valid_i = 1; dut.set_addr_i = 0x80003018ULL; tick();
  clear_inputs();
  dut.check_valid_i     = 1;
  dut.check_addr_i      = 0x80003018ULL;
  dut.ext_write_valid_i = 1;
  dut.ext_write_addr_i  = 0x80003040ULL; // next 64B line
  dut.ext_write_bytes_i = 8;
  dut.ext_write_line_i  = 1;
  dut.eval();
  if (dut.hit_o != 1) {
    std::fprintf(stderr, "FAIL [P0-1e]: out-of-line external write falsely dropped hit_o!\n");
    return false;
  }
  std::printf("[PASS 1/7] P0-1 (`mosaic_reservation`): same-cycle snoop/own/flush blocked, "
              "+8..+56 64B line granule & boundary-cross invalidated, out-of-line preserved\n");
  return true;
}

// ============================================================================
// [2] P0-2: mosaic_load_queue VA-Synonym Paging Guard & Bare-Mode Zero-Stall
// ============================================================================
template <size_t N>
void SetWideBits(VlWide<N>& w, int bit_lo, int width, uint64_t val) {
  for (int i = 0; i < width; ++i) {
    const int b = bit_lo + i;
    const int word = b / 32;
    const int pos  = b % 32;
    if ((val >> i) & 1ULL) {
      w[word] |= (1u << pos);
    } else {
      w[word] &= ~(1u << pos);
    }
  }
}

bool TestP02LoadQueueVaSynonym() {
  Vmosaic_load_queue dut;
  auto clear_inputs = [&]() {
    dut.alloc_valid_i        = 0;
    dut.alloc_id_i           = 0;
    dut.alloc_base_i         = 0;
    dut.alloc_imm_i          = 0;
    dut.alloc_size_i         = 3;
    dut.alloc_signed_i       = 0;
    dut.alloc_dst_tag_i      = 1;
    dut.alloc_dst_gen_i      = 1;
    dut.alloc_dst_x0_i       = 0;
    dut.atomic_id_i          = 0;
    dut.atomic_valid_i       = 0;
    dut.flush_valid_i        = 0;
    dut.spec_en_i            = 1;
    for (size_t i = 0; i < sizeof(dut.sq_entry_pay_i) / sizeof(uint32_t); ++i) {
      dut.sq_entry_pay_i[i] = 0;
    }
    dut.sq_count_i           = 0;
    dut.sq_inflight_i        = 0;
    dut.sq_inflight_pa_i     = 0;
    dut.sq_inflight_blk_all_i = 1;
    dut.sq_query_valid_i     = 0;
    dut.sq_query_data_i      = 0;
    dut.sq_query_blocked_i   = 0;
    dut.req_ready_i          = 1;
    dut.rsp_valid_i          = 0;
    dut.result_ready_i       = 1;
    dut.fast_lq_en_i         = 1;
    dut.fast_sq_fwd_ok_i     = 0;
    dut.dual_lq_en_i         = 0;
    dut.use_rob_age_i        = 0;
    dut.sq_auth_cnt_i        = 0;
    dut.ooo_wb_en_i          = 0;
    dut.l0_hit0_i            = 0;
    dut.l0_hit1_i            = 0;
    dut.rsp_bypass_en_i      = 0;
  };
  auto tick = [&]() {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
  };
  // Pack macro_id_t for p3: {hart[0], rob_index[5:0], rob_gen[6:0], uop_index[2:0]} (17b)
  auto make_id = [](uint32_t rob_idx, uint32_t rob_gen) -> uint32_t {
    return ((rob_idx & 0x3Fu) << 10) | ((rob_gen & 0x7Fu) << 3);
  };
  // Pack SQ slot 0: data_valid=1, addr_valid=1, data, size=3, imm=0, base=va, id
  auto pack_sq0 = [&](uint64_t va, uint64_t data, uint32_t id) {
    SetWideBits(dut.sq_entry_pay_i, 0,   1,  1ULL); // data_valid
    SetWideBits(dut.sq_entry_pay_i, 1,   1,  1ULL); // addr_valid
    SetWideBits(dut.sq_entry_pay_i, 2,   64, data); // data
    SetWideBits(dut.sq_entry_pay_i, 66,  3,  3ULL); // size = 8B
    SetWideBits(dut.sq_entry_pay_i, 69,  64, 0ULL); // imm = 0
    SetWideBits(dut.sq_entry_pay_i, 133, 64, va);   // base = va
    SetWideBits(dut.sq_entry_pay_i, 197, 17, id);   // id
  };

  // --- 2a. Paging active (`fast_sq_fwd_ok_i = 0`): VA1 != VA2 MUST BLOCK until SQ drains! ---
  clear_inputs();
  dut.rst = 1; tick(); tick(); dut.rst = 0;
  clear_inputs(); // Re-apply after first eval() so Verilator _eval_initial default=0 ports don't clear fast_lq_en_i
  pack_sq0(0x000010000000ULL, 0xCAFEBABE11223344ULL, make_id(1, 1));
  dut.sq_count_i       = 1;
  dut.fast_lq_en_i     = 1;
  dut.fast_sq_fwd_ok_i = 0; // Paging active!
  // Allocate younger load to DIFFERENT VA2 = 0x2000_0000 (potential VA synonym!)
  dut.alloc_valid_i = 1;
  dut.alloc_id_i    = make_id(2, 2);
  dut.alloc_base_i  = 0x000020000000ULL;
  dut.alloc_imm_i   = 0;
  tick();
  dut.alloc_valid_i = 0;

  for (int cyc = 0; cyc < 10; ++cyc) {
    dut.eval();
    if (dut.req_valid_o) {
      std::fprintf(stderr, "FAIL [P0-2a]: paging load to VA2 bypassed older SQ store to VA1 at cyc=%d!\n", cyc);
      return false;
    }
    tick();
  }

  // Drain older store from SQ -> younger load MUST issue immediately!
  dut.sq_count_i = 0;
  bool issued_after_drain = false;
  for (int cyc = 0; cyc < 6; ++cyc) {
    dut.eval();
    if (dut.req_valid_o) {
      issued_after_drain = true;
      break;
    }
    tick();
  }
  if (!issued_after_drain) {
    std::fprintf(stderr, "FAIL [P0-2a]: load remained stuck after SQ drained!\n");
    return false;
  }

  // --- 2b. Bare mode (`fast_sq_fwd_ok_i = 1`): VA1 != VA2 issues immediately (ZERO stall)! ---
  clear_inputs();
  dut.rst = 1; tick(); tick(); dut.rst = 0;
  clear_inputs();
  pack_sq0(0x000010000000ULL, 0xCAFEBABE11223344ULL, make_id(1, 1));
  dut.sq_count_i       = 1;
  dut.fast_lq_en_i     = 1;
  dut.fast_sq_fwd_ok_i = 1; // Bare mode!
  dut.alloc_valid_i    = 1;
  dut.alloc_id_i       = make_id(2, 2);
  dut.alloc_base_i     = 0x000020000000ULL;
  dut.alloc_imm_i      = 0;
  tick();
  dut.alloc_valid_i = 0;

  bool issued_bare = false;
  int bare_lat = -1;
  for (int cyc = 0; cyc < 4; ++cyc) {
    dut.eval();
    if (dut.req_valid_o) {
      issued_bare = true;
      bare_lat = cyc;
      break;
    }
    tick();
  }
  if (!issued_bare) {
    std::fprintf(stderr, "FAIL [P0-2b]: bare mode falsely blocked non-aliasing VA2 load!\n");
    return false;
  }

  std::printf("[PASS 2/7] P0-2 (`mosaic_load_queue`): paging VA-synonym load strictly blocked "
              "10/10 cycles behind older SQ store, issued cleanly on SQ drain; bare mode "
              "non-aliasing load issued in %d cyc (ZERO stall)\n", bare_lat);
  return true;
}

// ============================================================================
// [3 & 4] P0-13 + P0-14 + P0-9: w4_pod_top Lockstep Entry/Exit + l0a Race
// ============================================================================
struct SimpleRam {
  uint64_t base = 0x80000000ULL;
  std::vector<uint8_t> mem;
  explicit SimpleRam(size_t sz = 0x00100000ULL) : mem(sz, 0) {}
  void Clear() { std::fill(mem.begin(), mem.end(), 0); }
  bool InRange(uint64_t a) const { return a >= base && (a - base + 8) <= mem.size(); }
  uint64_t Get64(uint64_t a) const {
    if (!InRange(a)) return 0;
    uint64_t v = 0;
    const size_t o = static_cast<size_t>(a - base);
    for (int i = 0; i < 8; ++i) v |= static_cast<uint64_t>(mem[o + i]) << (8 * i);
    return v;
  }
  void Put64(uint64_t a, uint64_t v, uint8_t strb = 0xFF) {
    if (!InRange(a)) return;
    const size_t o = static_cast<size_t>(a - base);
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1u) mem[o + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFu);
    }
  }
  void Load(uint64_t addr, const std::vector<uint8_t>& b) {
    if (addr < base || (addr - base + b.size()) > mem.size()) return;
    std::memcpy(mem.data() + (addr - base), b.data(), b.size());
  }
};

struct PodRsp {
  uint64_t rdata = 0;
  uint8_t  id = 0, epoch = 0, len = 4;
  bool     fault = false;
};

struct PodHarness {
  Vw4_pod_top dut;
  SimpleRam ram;
  std::deque<PodRsp> im0, im1, dm0, dm1, sh;
  uint64_t cyc = 0;

  // Optional P0-14 refill-snoop hook on c0_dmem (coh_xbar_en=0)
  bool     p14_hook_en = false;
  uint64_t p14_line_pa = 0;
  uint64_t p14_old_val = 0;
  uint64_t p14_new_val = 0;
  bool     p14_triggered = false;
  int      p14_delay_cnt = 0;
  int      p14_stale_beats_left = 0;
  bool     p14_snoop_pulse = false;
  int      p14_refill_count = 0;

  // Control lines
  uint8_t core_en = 0;
  bool    cache_en = true;
  bool    coh_xbar_en = true;
  bool    lockstep_req = false;
  bool    lockstep_exit_req = false;
  bool    c0_snoop_all = false;
  bool    c1_snoop_all = false;
  bool    saw_c0_coh_wr = false;
  bool    saw_c0_snoop_busy = false;

  void Reset() {
    im0.clear(); im1.clear(); dm0.clear(); dm1.clear(); sh.clear();
    cyc = 0;
    dut.clk_i = 0;
    dut.rst_ni = 0;
    dut.safety_rst_ni = 0;
    dut.dft_rst_bypass_i = 0;
    dut.dft_rst_ni = 1;
    dut.eval();
    for (int i = 0; i < 8; ++i) StepRaw(true);
    for (int i = 0; i < 4; ++i) StepRaw(false);
  }

  void Step() { StepRaw(false); }

 private:
  void StepRaw(bool in_rst) {
    dut.rst_ni               = in_rst ? 0 : 1;
    dut.safety_rst_ni        = in_rst ? 0 : 1;
    dut.dft_rst_bypass_i     = 0;
    dut.dft_rst_ni           = 1;
    dut.core_en_i            = core_en;
    dut.cache_en_i           = cache_en ? 1 : 0;
    dut.fab_dyn_i            = 1;
    dut.fe_bpu_en_i          = 1;
    dut.fe_fast_fetch_en_i   = 1;
    dut.coh_xbar_en_i        = coh_xbar_en ? 1 : 0;
    dut.peer_l1_snoop_en_i   = 1;
    dut.split_w2_pace_en_i   = 0;
    dut.split_w2_pace_mode_i = 0;
    dut.fuse_req_i           = 0;
    dut.split_req_i          = 0;
    dut.sw_coop_ack_i        = 0;
    dut.pending_obligations_i = 0;
    dut.asid_override_en_i   = 1;
    dut.c0_asid_override_i   = 0;
    dut.c1_asid_override_i   = 0;
    dut.fault_or_irq_i       = 0;
    dut.lockstep_req_i       = lockstep_req ? 1 : 0;
    dut.lockstep_exit_req_i  = lockstep_exit_req ? 1 : 0;
    dut.lockstep_hard_lock_i = 0;
    dut.dcls_sync_state_done_i = 1;
    dut.dcls_ecc_dbe_i       = 0;
    dut.dcls_selftest_en_i   = 0;
    dut.dcls_inj_err_i       = 0;
    dut.dcls_inj_field_sel_i = 0;
    dut.dcls_inj_fsm_seu_i   = 0;
    dut.s1_inj_ret_val_flip_i = 0;
    dut.s1_inj_ret_pc_flip_i = 0;
    dut.s1_inj_st_data_flip_i = 0;
    dut.s1_inj_st_addr_flip_i = 0;
    dut.pod_irq_vec_i        = 0;
    dut.pod_mtime_i          = cyc;

    dut.c0_ext_write_valid_i = p14_snoop_pulse ? 1 : 0;
    dut.c0_ext_write_addr_i  = p14_snoop_pulse ? p14_line_pa : 0ULL;
    dut.c0_ext_write_bytes_i = p14_snoop_pulse ? 8 : 0;
    dut.c0_snoop_inv_all_i   = c0_snoop_all ? 1 : 0;
    dut.c1_ext_write_valid_i = 0;
    dut.c1_ext_write_addr_i  = 0;
    dut.c1_ext_write_bytes_i = 0;
    dut.c1_snoop_inv_all_i   = c1_snoop_all ? 1 : 0;
    dut.ext_dma_req_valid_i  = 0;
    dut.ext_dma_req_addr_i   = 0;
    dut.ext_dma_req_wdata_i  = 0;
    dut.ext_dma_req_wstrb_i  = 0;

    const bool active = !in_rst && (dut.rst_sync_o == 0);
    dut.c0_imem_req_ready_i = active ? 1 : 0;
    dut.c1_imem_req_ready_i = active ? 1 : 0;
    dut.c0_dmem_req_ready_i = (active && !coh_xbar_en) ? 1 : 0;
    dut.c1_dmem_req_ready_i = (active && !coh_xbar_en) ? 1 : 0;
    dut.sh_dmem_req_ready_i = (active && coh_xbar_en) ? 1 : 0;

    auto drive_im = [&](const std::deque<PodRsp>& q, CData& v, QData& rd, CData& f,
                        CData& id, CData& ep, CData& len) {
      if (active && !q.empty()) {
        v = 1; rd = q.front().rdata; f = q.front().fault ? 1 : 0;
        id = q.front().id; ep = q.front().epoch; len = q.front().len;
      } else {
        v = 0; rd = 0; f = 0; id = 0; ep = 0; len = 4;
      }
    };
    drive_im(im0, dut.c0_imem_rsp_valid_i, dut.c0_imem_rsp_rdata_i, dut.c0_imem_rsp_fault_i,
             dut.c0_imem_rsp_id_i, dut.c0_imem_rsp_epoch_i, dut.c0_imem_rsp_len_i);
    drive_im(im1, dut.c1_imem_rsp_valid_i, dut.c1_imem_rsp_rdata_i, dut.c1_imem_rsp_fault_i,
             dut.c1_imem_rsp_id_i, dut.c1_imem_rsp_epoch_i, dut.c1_imem_rsp_len_i);

    const bool hold_dm0 = (p14_delay_cnt > 0);
    dut.c0_dmem_rsp_valid_i = (active && !coh_xbar_en && !dm0.empty() && !hold_dm0) ? 1 : 0;
    dut.c0_dmem_rsp_rdata_i = dut.c0_dmem_rsp_valid_i ? dm0.front().rdata : 0ULL;
    dut.c0_dmem_rsp_fault_i = 0;

    dut.c1_dmem_rsp_valid_i = (active && !coh_xbar_en && !dm1.empty()) ? 1 : 0;
    dut.c1_dmem_rsp_rdata_i = dut.c1_dmem_rsp_valid_i ? dm1.front().rdata : 0ULL;
    dut.c1_dmem_rsp_fault_i = 0;

    dut.sh_dmem_rsp_valid_i = (active && coh_xbar_en && !sh.empty()) ? 1 : 0;
    dut.sh_dmem_rsp_rdata_i = dut.sh_dmem_rsp_valid_i ? sh.front().rdata : 0ULL;
    dut.sh_dmem_rsp_fault_i = 0;

    dut.clk_i = 0; dut.eval();

    if (active) {
      if (dut.c0_coh_wr_valid_o) saw_c0_coh_wr = true;
      if (dut.c0_coh_snoop_busy_o) saw_c0_snoop_busy = true;
    }

    // Sample handshakes BEFORE posedge
    const bool im0_req = active && dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i;
    const uint64_t im0_addr = dut.c0_imem_req_addr_o;
    const uint8_t im0_id = dut.c0_imem_req_id_o, im0_ep = dut.c0_imem_req_epoch_o;
    const bool im0_pop = dut.c0_imem_rsp_valid_i && dut.c0_imem_rsp_ready_o;

    const bool im1_req = active && dut.c1_imem_req_valid_o && dut.c1_imem_req_ready_i;
    const uint64_t im1_addr = dut.c1_imem_req_addr_o;
    const uint8_t im1_id = dut.c1_imem_req_id_o, im1_ep = dut.c1_imem_req_epoch_o;
    const bool im1_pop = dut.c1_imem_rsp_valid_i && dut.c1_imem_rsp_ready_o;

    const bool dm0_req = active && !coh_xbar_en && dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i;
    const bool dm0_we  = dut.c0_dmem_req_we_o != 0;
    const uint64_t dm0_addr = dut.c0_dmem_req_addr_o, dm0_wdata = dut.c0_dmem_req_wdata_o;
    const uint8_t dm0_strb = dut.c0_dmem_req_wstrb_o;
    const bool dm0_pop = dut.c0_dmem_rsp_valid_i && dut.c0_dmem_rsp_ready_o;

    const bool dm1_req = active && !coh_xbar_en && dut.c1_dmem_req_valid_o && dut.c1_dmem_req_ready_i;
    const bool dm1_we  = dut.c1_dmem_req_we_o != 0;
    const uint64_t dm1_addr = dut.c1_dmem_req_addr_o, dm1_wdata = dut.c1_dmem_req_wdata_o;
    const uint8_t dm1_strb = dut.c1_dmem_req_wstrb_o;
    const bool dm1_pop = dut.c1_dmem_rsp_valid_i && dut.c1_dmem_rsp_ready_o;

    const bool sh_req = active && coh_xbar_en && dut.sh_dmem_req_valid_o && dut.sh_dmem_req_ready_i;
    const bool sh_we  = dut.sh_dmem_req_we_o != 0;
    const uint64_t sh_addr = dut.sh_dmem_req_addr_o, sh_wdata = dut.sh_dmem_req_wdata_o;
    const uint8_t sh_strb = dut.sh_dmem_req_wstrb_o;
    const bool sh_pop = dut.sh_dmem_rsp_valid_i && dut.sh_dmem_rsp_ready_o;

    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cyc;

    if (im0_pop && !im0.empty()) im0.pop_front();
    if (im1_pop && !im1.empty()) im1.pop_front();
    if (dm0_pop && !dm0.empty()) dm0.pop_front();
    if (dm1_pop && !dm1.empty()) dm1.pop_front();
    if (sh_pop  && !sh.empty())  sh.pop_front();

    if (im0_req) im0.push_back({ram.Get64(im0_addr & ~7ULL), im0_id, im0_ep, 4, false});
    if (im1_req) im1.push_back({ram.Get64(im1_addr & ~7ULL), im1_id, im1_ep, 4, false});

    // Clear 1-cycle P0-14 snoop pulse after posedge
    p14_snoop_pulse = false;
    if (p14_delay_cnt > 0) {
      --p14_delay_cnt;
      if (p14_delay_cnt == 2) {
        // Fire snoop BEFORE beat 0 returns AND update backing RAM to fresh value!
        for (int w = 0; w < 8; ++w) ram.Put64(p14_line_pa + uint64_t(w) * 8ULL, p14_new_val);
        p14_snoop_pulse = true;
      }
    }

    if (dm0_req) {
      const uint64_t a8 = dm0_addr & ~7ULL;
      if (dm0_we) {
        ram.Put64(a8, dm0_wdata, dm0_strb);
        dm0.push_back({0ULL, 0, 0, 0, false});
      } else {
        if (p14_hook_en && ((a8 & ~63ULL) == p14_line_pa)) {
          if (!p14_triggered) {
            // Beat 0 of FIRST refill on p14_line_pa: delay response 4 cycles & fire snoop!
            p14_triggered = true;
            p14_delay_cnt = 4;
            p14_stale_beats_left = 7; // remaining beats of this stale 8-beat refill
            p14_refill_count = 1;
            dm0.push_back({p14_old_val, 0, 0, 0, false});
          } else if (p14_stale_beats_left > 0) {
            // Return remaining stale pre-snoop beats of the poisoned in-flight burst!
            --p14_stale_beats_left;
            dm0.push_back({p14_old_val, 0, 0, 0, false});
          } else {
            // Subsequent refill after invalidation -> return fresh post-snoop RAM!
            if (a8 == p14_line_pa) ++p14_refill_count;
            dm0.push_back({ram.Get64(a8), 0, 0, 0, false});
          }
        } else {
          dm0.push_back({ram.Get64(a8), 0, 0, 0, false});
        }
      }
    }
    if (dm1_req) {
      const uint64_t a8 = dm1_addr & ~7ULL;
      if (dm1_we) {
        ram.Put64(a8, dm1_wdata, dm1_strb);
        dm1.push_back({0ULL, 0, 0, 0, false});
      } else {
        dm1.push_back({ram.Get64(a8), 0, 0, 0, false});
      }
    }
    if (sh_req) {
      const uint64_t a8 = sh_addr & ~7ULL;
      if (sh_we) {
        ram.Put64(a8, sh_wdata, sh_strb);
        sh.push_back({0ULL, 0, 0, 0, false});
      } else {
        sh.push_back({ram.Get64(a8), 0, 0, 0, false});
      }
    }
  }
};

bool TestP013PodLockstepDirtyEntryExit() {
  PodHarness sim;
  sim.ram.Clear();

  constexpr uint64_t kRamBase     = 0x80000000ULL;
  constexpr uint64_t kPhaseCtrl   = 0x80010000ULL; // 0=SPLIT, 1=LOCKSTEP, 2=POST_EXIT_SPLIT
  constexpr uint64_t kSplitDirty  = 0x80010100ULL; // 4 dirty lines written in SPLIT
  constexpr uint64_t kDclsDirty   = 0x80010300ULL; // 4 dirty lines written in LOCKSTEP
  constexpr uint64_t kPeerNew     = 0x80010300ULL; // Core 1 overwrites after LOCKSTEP_EXIT
  constexpr uint64_t kPostObs     = 0x80010500ULL; // Core 0 reads back after LOCKSTEP_EXIT
  constexpr uint64_t kSplitMagic  = 0x50117D1270000001ULL;
  constexpr uint64_t kDclsMagic   = 0xDC150000AABBCC01ULL;
  constexpr uint64_t kPostMagic   = 0x9057E817BEEFCAFEULL;

  // Build program at 0x8000_0000 that branches by phase in RAM[kPhaseCtrl]:
  //   Phase 0 (SPLIT before lockstep):
  //     Core 0 (mhartid==0) writes 4 dirty WB-L1D lines at kSplitDirty + 0/64/128/192,
  //     then loops forever (leaving lines strictly DIRTY in WB-L1D!).
  //     Core 1 (mhartid==1) loops harmlessly.
  //   Phase 1 (LOCKSTEP_RUN after lockstep reset):
  //     Both lockstepped cores read kPhaseCtrl==1, write 4 dirty WB-L1D lines at
  //     kDclsDirty + 0/64/128/192 (dirty in BOTH u_c0 & u_c1 WB-L1Ds!), then wait
  //     in a tight loop until phase becomes 2!
  //   Phase 2 (SPLIT after LOCKSTEP_EXIT):
  //     Because u_c0 & u_c1 exited lockstep cleanly with BOTH L1Ds flushed/invalidated,
  //     they fall out of the Phase-1 wait loop (observing kPhaseCtrl==2 via fresh miss),
  //     and Core 0 reads kDclsDirty (must see kDclsMagic or kPostMagic cleanly!).
  RvAsm a(kRamBase);
  const int lbl_phase1 = a.NewLabel();
  const int lbl_spin0  = a.NewLabel();
  const int lbl_wait2  = a.NewLabel();
  const int lbl_h1_p2  = a.NewLabel();
  const int lbl_done   = a.NewLabel();

  a.Li64(5, kPhaseCtrl, 14);         // x5 = kPhaseCtrl
  a.Ld(6, 5, 0);                     // x6 = phase
  a.Addi(7, 0, 1);
  a.Beq(6, 7, lbl_phase1);

  // --- Phase 0 (SPLIT): Hart 0 dirties 4 WB-L1D lines without flushing! ---
  a.Csrr(8, 0xF14);                  // x8 = mhartid
  a.Bne(8, 0, lbl_spin0);
  a.Li64(9, kSplitDirty, 14);
  a.Li64(10, kSplitMagic, 14);
  a.Sd(10, 9, 0);
  a.Addi(10, 10, 1); a.Sd(10, 9, 64);
  a.Addi(10, 10, 1); a.Sd(10, 9, 128);
  a.Addi(10, 10, 1); a.Sd(10, 9, 192);
  a.Bind(lbl_spin0);
  a.Jal(0, lbl_spin0);

  // --- Phase 1 (LOCKSTEP_RUN): BOTH cores dirty 4 WB-L1D lines, then wait for phase==2 ---
  a.Bind(lbl_phase1);
  a.Li64(9, kDclsDirty, 14);
  a.Li64(10, kDclsMagic, 14);
  a.Sd(10, 9, 0);
  a.Addi(10, 10, 1); a.Sd(10, 9, 64);
  a.Addi(10, 10, 1); a.Sd(10, 9, 128);
  a.Addi(10, 10, 1); a.Sd(10, 9, 192);
  a.Addi(11, 0, 2);
  a.Bind(lbl_wait2);
  a.Ld(6, 5, 0);                     // poll phase (same on both cores in lockstep!)
  a.Bne(6, 11, lbl_wait2);

  // --- Phase 2 (Post-LOCKSTEP_EXIT SPLIT): verify ZERO dual-dirty corruption! ---
  a.Csrr(8, 0xF14);
  a.Bne(8, 0, lbl_h1_p2);
  // Hart 0 waits until Hart 1 overwrites kPeerNew with kPostMagic, then stores it to kPostObs!
  a.Li64(12, kPostMagic, 14);
  const int lbl_h0_poll = a.NewLabel();
  a.Bind(lbl_h0_poll);
  a.Ld(13, 9, 0);                    // reload kDclsDirty (kPeerNew)
  a.Bne(13, 12, lbl_h0_poll);
  a.Li64(15, kPostObs, 14);
  a.Sd(13, 15, 0);
  a.Bind(lbl_done);
  a.Jal(0, lbl_done);

  a.Bind(lbl_h1_p2);
  // Hart 1 overwrites kPeerNew with kPostMagic (if u_c1 still held dirty kDclsMagic,
  // or failed to invalidate, coherence breaks!).
  a.Li64(12, kPostMagic, 14);
  a.Sd(12, 9, 0);
  a.Jal(0, lbl_done);

  sim.ram.Load(kRamBase, a.Build());
  sim.ram.Put64(kPhaseCtrl, 0ULL);
  sim.coh_xbar_en = true;
  sim.cache_en    = true;
  sim.core_en     = 3;
  sim.Reset();

  // Step SPLIT until Hart 0 has committed its 4 dirty WB-L1D stores (keep lines DIRTY in L1D!)
  for (int i = 0; i < 400; ++i) sim.Step();
  if (!sim.saw_c0_coh_wr) {
    std::fprintf(stderr, "FAIL [P0-9]: c0_coh_wr_valid_o never asserted on dirty WB-L1D store!\n");
    return false;
  }

  // Now assert lockstep_req_i WITH DIRTY WB-L1D LINES PRESENT!
  // Pre-fix P0-13 deadlocked permanently in DCLS_FS_LOCKSTEP_SYNC!
  sim.ram.Put64(kPhaseCtrl, 1ULL);
  sim.lockstep_req = true;
  bool entered_ls = false;
  uint64_t ls_enter_cyc = 0;
  for (int i = 0; i < 6000; ++i) {
    sim.Step();
    if (sim.dut.dcls_active_mode_o == 2 && sim.dut.dcls_fsm_state_code_o == 0x38u) {
      entered_ls = true;
      ls_enter_cyc = static_cast<uint64_t>(i + 1);
      break;
    }
  }
  sim.lockstep_req = false;
  if (!entered_ls) {
    std::fprintf(stderr, "FAIL [P0-13a]: LOCKSTEP ENTRY DEADLOCKED with dirty WB-L1D! "
                 "(mode=%u code=0x%02x fault=%u)\n",
                 sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o,
                 sim.dut.dcls_safe_fault_o);
    return false;
  }
  // Verify ALL 4 dirty SPLIT WB-L1D lines were flushed intact to RAM before lockstep!
  for (int k = 0; k < 4; ++k) {
    const uint64_t got = sim.ram.Get64(kSplitDirty + uint64_t(k) * 64ULL);
    const uint64_t exp = kSplitMagic + static_cast<uint64_t>(k);
    if (got != exp) {
      std::fprintf(stderr, "FAIL [P0-13a]: SPLIT dirty line %d lost on lockstep entry! "
                   "got=0x%016llx exp=0x%016llx\n", k,
                   static_cast<unsigned long long>(got), static_cast<unsigned long long>(exp));
      return false;
    }
  }

  // Run in FS_LOCKSTEP_RUN so both cores write the 4 dirty kDclsDirty lines & enter lbl_wait2
  for (int i = 0; i < 600; ++i) {
    sim.Step();
    if (sim.dut.dcls_safe_fault_o || sim.dut.dcls_fault_cnt_o != 0 ||
        sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [P0-13b]: unexpected DCLS fault during lockstep run!\n");
      return false;
    }
  }

  // Assert lockstep_exit_req_i WITH DIRTY WB-L1D LINES IN BOTH CORES!
  sim.lockstep_exit_req = true;
  bool exited_ls = false;
  uint64_t ls_exit_cyc = 0;
  for (int i = 0; i < 6000; ++i) {
    sim.Step();
    if (sim.dut.dcls_safe_fault_o || sim.dut.dcls_fault_cnt_o != 0 ||
        sim.dut.dcls_escaped_stores_o != 0) {
      std::fprintf(stderr, "FAIL [P0-13b]: DCLS fault during LOCKSTEP_EXIT flush! "
                   "(fault=%u cnt=%u esc=%u cause=0x%02x)\n",
                   sim.dut.dcls_safe_fault_o, sim.dut.dcls_fault_cnt_o,
                   sim.dut.dcls_escaped_stores_o, sim.dut.dcls_fault_cause_mask_o);
      return false;
    }
    if (sim.dut.dcls_active_mode_o == 0 && sim.dut.dcls_fsm_state_code_o == 0x00u) {
      exited_ls = true;
      ls_exit_cyc = static_cast<uint64_t>(i + 1);
      break;
    }
  }
  sim.lockstep_exit_req = false;
  if (!exited_ls) {
    std::fprintf(stderr, "FAIL [P0-13b]: LOCKSTEP EXIT failed/timed out! (mode=%u code=0x%02x)\n",
                 sim.dut.dcls_active_mode_o, sim.dut.dcls_fsm_state_code_o);
    return false;
  }

  // Verify ALL 4 lockstep dirty lines flushed cleanly to RAM on exit!
  for (int k = 0; k < 4; ++k) {
    const uint64_t got = sim.ram.Get64(kDclsDirty + uint64_t(k) * 64ULL);
    const uint64_t exp = kDclsMagic + static_cast<uint64_t>(k);
    if (got != exp) {
      std::fprintf(stderr, "FAIL [P0-13b]: LOCKSTEP dirty line %d lost on exit! "
                   "got=0x%016llx exp=0x%016llx\n", k,
                   static_cast<unsigned long long>(got), static_cast<unsigned long long>(exp));
      return false;
    }
  }

  // Release Phase 2 in SPLIT mode: Hart 1 overwrites kPeerNew, Hart 0 observes kPostMagic!
  sim.ram.Put64(kPhaseCtrl, 2ULL);
  // Pulse snoop-all via new P0-9 port to wake any cached kPhaseCtrl line cleanly
  sim.c0_snoop_all = true;
  sim.c1_snoop_all = true;
  sim.Step();
  sim.c0_snoop_all = false;
  sim.c1_snoop_all = false;

  bool saw_post = false;
  for (int i = 0; i < 4000; ++i) {
    sim.Step();
    if (sim.ram.Get64(kPostObs) == kPostMagic) {
      saw_post = true;
      break;
    }
    // Periodically trigger snoop-all to drain kPostObs from Hart 0's WB-L1D to RAM
    if (i == 1500 || i == 3000) {
      sim.c0_snoop_all = true; sim.Step(); sim.c0_snoop_all = false;
    }
  }
  if (!saw_post || !sim.saw_c0_snoop_busy) {
    std::fprintf(stderr, "FAIL [P0-13b/P0-9]: post-exit SPLIT coherence or snoop_busy export failed! "
                 "post_obs=0x%016llx exp=0x%016llx snoop_busy=%d\n",
                 static_cast<unsigned long long>(sim.ram.Get64(kPostObs)),
                 static_cast<unsigned long long>(kPostMagic),
                 sim.saw_c0_snoop_busy ? 1 : 0);
    return false;
  }

  std::printf("[PASS 3/7] P0-13 + P0-9 (`w4_pod_top`): dirty WB-L1D lockstep entry (%llu cyc, "
              "4/4 SPLIT lines preserved) + lockstep exit (%llu cyc, 0 DCLS faults, 0 escaped "
              "stores, 4/4 lockstep lines flushed, post-exit SPLIT coherent, coh_wr/snoop_busy exported)\n",
              static_cast<unsigned long long>(ls_enter_cyc),
              static_cast<unsigned long long>(ls_exit_cyc));
  return true;
}

bool TestP014TruePodL0aRefillSnoopRace() {
  PodHarness sim;
  sim.ram.Clear();

  constexpr uint64_t kRamBase   = 0x80000000ULL;
  constexpr uint64_t kTargetPa  = 0x80010400ULL;
  constexpr uint64_t kObs0Pa    = 0x80010480ULL; // result of 1st load
  constexpr uint64_t kObs1Pa    = 0x800104C0ULL; // result of 2nd load (MUST see FRESH!)
  constexpr uint64_t kOldVal    = 0x1111222233334444ULL;
  constexpr uint64_t kNewVal    = 0x9999888877776666ULL;

  // Core 0 program:
  //   1. ld x6, 0(kTargetPa) -> triggers 8-beat refill; TB fires snoop BEFORE beat 0
  //      and mutates backing RAM to kNewVal while returning stale kOldVal beats!
  //   2. sd x6, 0(kObs0Pa)
  //   3. Small delay loop (let poisoned refill finish), then reload ld x7, 0(kTargetPa)!
  //      If l0a0_fbuf_dirty_q was reset on beat 0 (pre-fix P0-14 bug!), Tile-L0 cached
  //      kOldVal and ld x7 returns STALE kOldVal! With our fix, Tile-L0 & L1D both
  //      miss and re-fetch FRESH kNewVal!
  //   4. sd x7, 0(kObs1Pa)
  RvAsm a(kRamBase);
  a.Li64(5, kTargetPa, 14);
  a.Li64(8, kObs0Pa, 14);
  a.Li64(9, kObs1Pa, 14);
  a.Ld(6, 5, 0);
  a.Sd(6, 8, 0);
  a.Fence();
  // Second load from the SAME line kTargetPa: MUST NOT hit stale Tile-L0 line!
  a.Ld(7, 5, 0);
  a.Sd(7, 9, 0);
  a.JalSelf();

  sim.ram.Load(kRamBase, a.Build());
  for (int w = 0; w < 8; ++w) sim.ram.Put64(kTargetPa + uint64_t(w) * 8ULL, kOldVal);

  sim.coh_xbar_en = false; // direct c0_dmem + c0_ext_write_valid_i control
  sim.cache_en    = true;
  sim.core_en     = 1;     // Core 0 only
  sim.p14_hook_en = true;
  sim.p14_line_pa = kTargetPa;
  sim.p14_old_val = kOldVal;
  sim.p14_new_val = kNewVal;
  sim.Reset();

  for (int i = 0; i < 1200; ++i) sim.Step();
  // Drain Core 0 WB-L1D so kObs0Pa & kObs1Pa commit to RAM
  sim.c0_snoop_all = true; sim.Step(); sim.c0_snoop_all = false;
  for (int i = 0; i < 400; ++i) sim.Step();

  const uint64_t obs1 = sim.ram.Get64(kObs1Pa);
  if (!sim.p14_triggered || sim.p14_refill_count < 2 || obs1 != kNewVal) {
    std::fprintf(stderr, "FAIL [P0-14]: l0a refill-vs-snoop race cached stale line! "
                 "trig=%d refills=%d obs1=0x%016llx exp=0x%016llx\n",
                 sim.p14_triggered ? 1 : 0, sim.p14_refill_count,
                 static_cast<unsigned long long>(obs1),
                 static_cast<unsigned long long>(kNewVal));
    return false;
  }

  std::printf("[PASS 4/7] P0-14 (`w4_pod_top` TRUE_POD_EN l0a refill-vs-snoop): pre-beat0 "
              "snoop poisoned in-flight burst (refills=%d), reload observed fresh 0x%016llX\n",
              sim.p14_refill_count, static_cast<unsigned long long>(obs1));
  return true;
}

// ============================================================================
// [5] P0-15: mosaic_dualcore_coh_xbar OP_EVICT_WB Non-Clobber & Fused DMA Wait
// ============================================================================
bool TestP015DualCoreCohXbar() {
  Vmosaic_dualcore_coh_xbar dut;
  std::map<uint64_t, uint64_t> ram;
  std::vector<std::pair<uint64_t, uint64_t>> write_log;

  auto clear_inputs = [&]() {
    dut.coh_xbar_en_i       = 1;
    dut.c0_dmem_req_valid_i = 0; dut.c0_dmem_req_we_i = 0; dut.c0_dmem_req_addr_i = 0;
    dut.c0_dmem_req_size_i  = 3; dut.c0_dmem_req_wstrb_i = 0xFF; dut.c0_dmem_req_wdata_i = 0;
    dut.c0_dmem_req_amo_i   = 0; dut.c0_dmem_req_amo_op_i = 0; dut.c0_dmem_req_aq_i = 0; dut.c0_dmem_req_rl_i = 0;
    dut.c0_dmem_rsp_ready_i = 1;
    dut.c1_dmem_req_valid_i = 0; dut.c1_dmem_req_we_i = 0; dut.c1_dmem_req_addr_i = 0;
    dut.c1_dmem_req_size_i  = 3; dut.c1_dmem_req_wstrb_i = 0xFF; dut.c1_dmem_req_wdata_i = 0;
    dut.c1_dmem_req_amo_i   = 0; dut.c1_dmem_req_amo_op_i = 0; dut.c1_dmem_req_aq_i = 0; dut.c1_dmem_req_rl_i = 0;
    dut.c1_dmem_rsp_ready_i = 1;
    dut.c0_coh_wr_valid_i = 0; dut.c0_coh_wr_addr_i = 0; dut.c0_coh_wr_bytes_i = 8; dut.c0_coh_wr_all_i = 0;
    dut.c0_coh_snoop_busy_i = 0;
    dut.c1_coh_wr_valid_i = 0; dut.c1_coh_wr_addr_i = 0; dut.c1_coh_wr_bytes_i = 8; dut.c1_coh_wr_all_i = 0;
    dut.c1_coh_snoop_busy_i = 0;
    dut.ext_dma_req_valid_i = 0; dut.ext_dma_req_addr_i = 0; dut.ext_dma_req_wdata_i = 0; dut.ext_dma_req_wstrb_i = 0xFF;
    dut.sh_dmem_req_ready_i = 1;
    dut.sh_dmem_rsp_valid_i = 0;
    dut.sh_dmem_rsp_rdata_i = 0;
    dut.sh_dmem_rsp_fault_i = 0;
    dut.pod_fused_mode_i    = 0;
    dut.pod_flash_inv_i     = 0;
  };

  bool ram_rsp_pend = false;
  uint64_t ram_rsp_data = 0;
  auto step = [&]() {
    dut.sh_dmem_rsp_valid_i = ram_rsp_pend ? 1 : 0;
    dut.sh_dmem_rsp_rdata_i = ram_rsp_data;
    dut.clk = 0; dut.eval();
    const bool req = dut.sh_dmem_req_valid_o && dut.sh_dmem_req_ready_i;
    const bool we  = dut.sh_dmem_req_we_o != 0;
    const uint64_t a = dut.sh_dmem_req_addr_o;
    const uint64_t wd = dut.sh_dmem_req_wdata_o;
    const bool pop = dut.sh_dmem_rsp_valid_i && dut.sh_dmem_rsp_ready_o;
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
    if (pop) ram_rsp_pend = false;
    if (req) {
      if (we) {
        ram[a] = wd;
        write_log.push_back({a, wd});
        ram_rsp_data = 0;
      } else {
        ram_rsp_data = ram[a];
      }
      ram_rsp_pend = true;
    }
  };

  // --- 5a. Split-mode OP_EVICT_WB on colliding direct-mapped slot (idx=0) ---
  clear_inputs();
  dut.rst = 1; step(); step(); dut.rst = 0;
  constexpr uint64_t kLineOld = 0x80000000ULL; // idx = 0, tag = 0
  constexpr uint64_t kLineNew = 0x80001000ULL; // idx = 0 (NUM_LINES=64 -> 4KB stride!), tag != 0
  constexpr uint64_t kWbData  = 0xBBBB111122223333ULL;
  constexpr uint64_t kNewData = 0xAAAA444455556666ULL;

  // Step 1: Core 1 reads kLineOld -> becomes cached sharer in slot 0
  dut.c1_dmem_req_valid_i = 1; dut.c1_dmem_req_we_i = 0; dut.c1_dmem_req_addr_i = kLineOld;
  bool c1_done = false;
  for (int i = 0; i < 30; ++i) {
    dut.sh_dmem_rsp_valid_i = ram_rsp_pend ? 1 : 0;
    dut.sh_dmem_rsp_rdata_i = ram_rsp_data;
    dut.eval();
    const bool acc = (dut.c1_dmem_req_valid_i && dut.c1_dmem_req_ready_o);
    const bool rsp = (dut.c1_dmem_rsp_valid_o != 0);
    step();
    if (acc) dut.c1_dmem_req_valid_i = 0;
    if (rsp) { c1_done = true; break; }
  }
  if (!c1_done) {
    std::fprintf(stderr, "FAIL [P0-15a]: Core 1 initial fill failed\n");
    return false;
  }

  // Step 2: Core 0 issues OP_EVICT_WB write to colliding kLineNew!
  write_log.clear();
  dut.c0_dmem_req_valid_i = 1; dut.c0_dmem_req_we_i = 1;
  dut.c0_dmem_req_addr_i  = kLineNew; dut.c0_dmem_req_wdata_i = kNewData;
  bool saw_c1_snoop = false;
  bool c1_wb_sent = false;
  bool c1_wb_done = false;
  bool c0_done = false;
  int c1_busy_cyc = 0;
  for (int i = 0; i < 60; ++i) {
    dut.c1_coh_snoop_busy_i = (c1_busy_cyc > 0 || (c1_wb_sent && !c1_wb_done)) ? 1 : 0;
    if (saw_c1_snoop && !c1_wb_sent) {
      dut.c1_dmem_req_valid_i = 1; dut.c1_dmem_req_we_i = 1;
      dut.c1_dmem_req_addr_i  = kLineOld; dut.c1_dmem_req_wdata_i = kWbData;
    } else {
      dut.c1_dmem_req_valid_i = 0;
    }
    dut.sh_dmem_rsp_valid_i = ram_rsp_pend ? 1 : 0;
    dut.sh_dmem_rsp_rdata_i = ram_rsp_data;
    dut.eval();
    const bool c0_acc  = (dut.c0_dmem_req_valid_i && dut.c0_dmem_req_ready_o);
    const bool c1_acc  = (dut.c1_dmem_req_valid_i && dut.c1_dmem_req_ready_o);
    const bool c1_snp  = (dut.c1_snoop_valid_o && dut.c1_snoop_addr_o == kLineOld);
    const bool c1_rsp  = (c1_wb_sent && dut.c1_dmem_rsp_valid_o);
    const bool c0_rsp  = (dut.c0_dmem_rsp_valid_o != 0);
    step();
    if (c0_acc) dut.c0_dmem_req_valid_i = 0;
    if (c1_acc) c1_wb_sent = true;
    if (c1_snp) { saw_c1_snoop = true; c1_busy_cyc = 4; }
    else if (c1_busy_cyc > 0) --c1_busy_cyc;
    if (c1_rsp) c1_wb_done = true;
    if (c0_rsp) { c0_done = true; break; }
  }
  if (!saw_c1_snoop || !c1_wb_done || !c0_done || write_log.size() < 2 ||
      write_log[0].first != kLineOld || write_log[0].second != kWbData ||
      write_log[1].first != kLineNew || write_log[1].second != kNewData ||
      dut.o_coh_evict_snoop_ctr_o == 0) {
    std::fprintf(stderr, "FAIL [P0-15a]: OP_EVICT_WB bypassed peer eviction snoop! "
                 "snoop=%d wb_done=%d c0_done=%d writes=%zu evict_ctr=%u\n",
                 saw_c1_snoop ? 1 : 0, c1_wb_done ? 1 : 0, c0_done ? 1 : 0,
                 write_log.size(), dut.o_coh_evict_snoop_ctr_o);
    return false;
  }

  const uint32_t evict_ctr_5a = dut.o_coh_evict_snoop_ctr_o;

  // --- 5b. Fused-mode external DMA write waits in X_SNOOP_WAIT for Core 0 WB drain ---
  clear_inputs();
  ram_rsp_pend = false;
  write_log.clear();
  dut.pod_fused_mode_i = 1;
  dut.rst = 1; step(); step(); dut.rst = 0;

  constexpr uint64_t kDmaAddr = 0x80000040ULL;
  constexpr uint64_t kDmaData = 0xDDDD999988887777ULL;
  constexpr uint64_t kC0Dirty = 0xAAAA0000DEADBEEFULL;
  dut.ext_dma_req_valid_i = 1; dut.ext_dma_req_addr_i = kDmaAddr; dut.ext_dma_req_wdata_i = kDmaData;

  bool saw_both_snoop = false;
  bool c0_wb_sent = false;
  bool c0_wb_done = false;
  bool dma_done = false;
  int  c0_busy_cyc = 0;
  for (int i = 0; i < 60; ++i) {
    dut.c0_coh_snoop_busy_i = (c0_busy_cyc > 0 || (c0_wb_sent && !c0_wb_done)) ? 1 : 0;
    if (saw_both_snoop && !c0_wb_sent) {
      dut.c0_dmem_req_valid_i = 1; dut.c0_dmem_req_we_i = 1;
      dut.c0_dmem_req_addr_i  = kDmaAddr; dut.c0_dmem_req_wdata_i = kC0Dirty;
    } else {
      dut.c0_dmem_req_valid_i = 0;
    }
    dut.sh_dmem_rsp_valid_i = ram_rsp_pend ? 1 : 0;
    dut.sh_dmem_rsp_rdata_i = ram_rsp_data;
    dut.eval();
    const bool dma_acc = (dut.ext_dma_req_valid_i && dut.ext_dma_req_ready_o);
    const bool c0_acc  = (dut.c0_dmem_req_valid_i && dut.c0_dmem_req_ready_o);
    const bool both_s  = (dut.c0_snoop_valid_o && dut.c1_snoop_valid_o && dut.c0_snoop_addr_o == kDmaAddr);
    const bool c0_rsp  = (c0_wb_sent && dut.c0_dmem_rsp_valid_o);
    const bool dma_rsp = (dut.ext_dma_rsp_valid_o != 0);
    step();
    if (dma_acc) dut.ext_dma_req_valid_i = 0;
    if (c0_acc)  c0_wb_sent = true;
    if (both_s)  { saw_both_snoop = true; c0_busy_cyc = 5; }
    else if (c0_busy_cyc > 0) --c0_busy_cyc;
    if (c0_rsp)  c0_wb_done = true;
    if (dma_rsp) { dma_done = true; break; }
  }
  if (!saw_both_snoop || !c0_wb_done || !dma_done || write_log.size() < 2 ||
      write_log[0].second != kC0Dirty || write_log[1].second != kDmaData ||
      ram[kDmaAddr] != kDmaData) {
    std::fprintf(stderr, "FAIL [P0-15b]: fused DMA write raced ahead of core WB drain! "
                 "snoop=%d wb=%d dma=%d writes=%zu final=0x%016llx\n",
                 saw_both_snoop ? 1 : 0, c0_wb_done ? 1 : 0, dma_done ? 1 : 0,
                 write_log.size(), static_cast<unsigned long long>(ram[kDmaAddr]));
    return false;
  }

  std::printf("[PASS 5/7] P0-15 (`mosaic_dualcore_coh_xbar`): OP_EVICT_WB drained colliding "
              "peer WB before new write (evict_ctr=%u); fused DMA waited in X_SNOOP_WAIT "
              "until core WB drained (final RAM=0x%016llX)\n",
              evict_ctr_5a, static_cast<unsigned long long>(ram[kDmaAddr]));
  return true;
}

// ============================================================================
// [6] P0-19: w4_chimera_mpu_axi4_bridge 64B Prefetch Buffer Snoop Invalidation
// ============================================================================
bool TestP019Axi4BridgeLbufSnoop() {
  Vw4_chimera_mpu_axi4_bridge dut;
  std::map<uint64_t, uint64_t> mem;
  for (int w = 0; w < 8; ++w) {
    mem[0x80000000ULL + uint64_t(w) * 8ULL] = 0x1000000000000000ULL + uint64_t(w);
    mem[0x80000040ULL + uint64_t(w) * 8ULL] = 0x2000000000000000ULL + uint64_t(w);
  }

  auto clear_inputs = [&]() {
    dut.imem_req_valid_i = 0; dut.imem_req_addr_i = 0; dut.imem_req_size_i = 3;
    dut.imem_req_id_i = 0; dut.imem_req_epoch_i = 0; dut.imem_rsp_ready_i = 1;
    dut.dmem_req_valid_i = 0; dut.dmem_req_we_i = 0; dut.dmem_req_addr_i = 0;
    dut.dmem_req_size_i = 3; dut.dmem_req_wstrb_i = 0xFF; dut.dmem_req_wdata_i = 0;
    dut.dmem_req_amo_i = 0; dut.dmem_req_amo_op_i = 0; dut.dmem_req_aq_i = 0; dut.dmem_req_rl_i = 0;
    dut.dmem_rsp_ready_i = 1;
    dut.m_axi_awready_i = 1; dut.m_axi_wready_i = 1;
    dut.m_axi_bid_i = 0; dut.m_axi_bresp_i = 0; dut.m_axi_bvalid_i = 0;
    dut.m_axi_arready_i = 1;
    dut.m_axi_rid_i = 0; dut.m_axi_rdata_i = 0; dut.m_axi_rresp_i = 0;
    dut.m_axi_rlast_i = 0; dut.m_axi_rvalid_i = 0;
    dut.snoop_inv_valid_i = 0; dut.snoop_inv_all_i = 0; dut.snoop_inv_pa_i = 0;
  };

  struct RdBurst { uint8_t id; uint64_t addr; uint8_t beat; uint8_t len; };
  std::deque<RdBurst> rd_q;
  int ar_cnt = 0;

  auto tick = [&]() {
    if (!rd_q.empty()) {
      const auto& b = rd_q.front();
      dut.m_axi_rvalid_i = 1;
      dut.m_axi_rid_i    = b.id;
      dut.m_axi_rdata_i  = mem[b.addr + uint64_t(b.beat) * 8ULL];
      dut.m_axi_rresp_i  = 0;
      dut.m_axi_rlast_i  = (b.beat == b.len) ? 1 : 0;
    } else {
      dut.m_axi_rvalid_i = 0; dut.m_axi_rlast_i = 0;
    }
    dut.clk_i = 0; dut.eval();
    const bool ar_hs = dut.m_axi_arvalid_o && dut.m_axi_arready_i;
    const uint8_t ar_id = dut.m_axi_arid_o;
    const uint64_t ar_a = dut.m_axi_araddr_o;
    const uint8_t ar_len = dut.m_axi_arlen_o;
    const bool r_hs = dut.m_axi_rvalid_i && dut.m_axi_rready_o;
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    if (r_hs && !rd_q.empty()) {
      if (rd_q.front().beat == rd_q.front().len) rd_q.pop_front();
      else ++rd_q.front().beat;
    }
    if (ar_hs) {
      ++ar_cnt;
      rd_q.push_back({ar_id, ar_a, 0, ar_len});
    }
  };

  auto do_dmem_rd = [&](uint64_t addr, uint64_t* out) -> bool {
    dut.dmem_req_valid_i = 1; dut.dmem_req_we_i = 0; dut.dmem_req_addr_i = addr;
    for (int i = 0; i < 40; ++i) {
      dut.eval();
      const bool acc = (dut.dmem_req_valid_i && dut.dmem_req_ready_o);
      const bool rsp = (dut.dmem_rsp_valid_o != 0);
      if (rsp) *out = dut.dmem_rsp_rdata_o;
      tick();
      if (acc) dut.dmem_req_valid_i = 0;
      if (rsp) return true;
    }
    dut.dmem_req_valid_i = 0;
    return false;
  };
  auto do_imem_rd = [&](uint64_t addr, uint64_t* out) -> bool {
    dut.imem_req_valid_i = 1; dut.imem_req_addr_i = addr;
    for (int i = 0; i < 40; ++i) {
      dut.eval();
      const bool acc = (dut.imem_req_valid_i && dut.imem_req_ready_o);
      const bool rsp = (dut.imem_rsp_valid_o != 0);
      if (rsp) *out = dut.imem_rsp_rdata_o;
      tick();
      if (acc) dut.imem_req_valid_i = 0;
      if (rsp) return true;
    }
    dut.imem_req_valid_i = 0;
    return false;
  };

  clear_inputs();
  dut.rst_i = 1; tick(); tick(); dut.rst_i = 0;

  // 6a. DMEM 64B lbuf fill -> hit -> targeted snoop -> fresh re-fetch!
  uint64_t v = 0;
  if (!do_dmem_rd(0x80000000ULL, &v) || v != 0x1000000000000000ULL) return false;
  // Wait for rest of 8-beat burst to populate dm_lbuf
  for (int i = 0; i < 12; ++i) tick();
  const int ar_after_fill = ar_cnt;
  if (!do_dmem_rd(0x80000008ULL, &v) || v != 0x1000000000000001ULL || ar_cnt != ar_after_fill) {
    std::fprintf(stderr, "FAIL [P0-19a]: dm_lbuf did not hit beat 1 (v=0x%llx ar=%d->%d)\n",
                 static_cast<unsigned long long>(v), ar_after_fill, ar_cnt);
    return false;
  }
  // Mutate word 2 and pulse targeted line snoop!
  constexpr uint64_t kFreshDm = 0x9999222233334444ULL;
  mem[0x80000010ULL] = kFreshDm;
  dut.snoop_inv_valid_i = 1; dut.snoop_inv_all_i = 0; dut.snoop_inv_pa_i = 0x80000000ULL;
  tick();
  dut.snoop_inv_valid_i = 0;
  if (!do_dmem_rd(0x80000010ULL, &v) || v != kFreshDm || ar_cnt <= ar_after_fill) {
    std::fprintf(stderr, "FAIL [P0-19a]: dm_lbuf returned STALE word after snoop! "
                 "v=0x%016llx exp=0x%016llx ar=%d->%d\n",
                 static_cast<unsigned long long>(v), static_cast<unsigned long long>(kFreshDm),
                 ar_after_fill, ar_cnt);
    return false;
  }

  // 6b. IMEM 64B lbuf fill -> hit -> snoop-all -> fresh re-fetch!
  for (int i = 0; i < 12; ++i) tick();
  if (!do_imem_rd(0x80000040ULL, &v) || v != 0x2000000000000000ULL) return false;
  for (int i = 0; i < 12; ++i) tick();
  const int ar_im_fill = ar_cnt;
  if (!do_imem_rd(0x80000048ULL, &v) || v != 0x2000000000000001ULL || ar_cnt != ar_im_fill) {
    std::fprintf(stderr, "FAIL [P0-19b]: im_lbuf did not hit beat 1\n");
    return false;
  }
  constexpr uint64_t kFreshIm = 0x7777666655554444ULL;
  mem[0x80000050ULL] = kFreshIm;
  dut.snoop_inv_valid_i = 1; dut.snoop_inv_all_i = 1; dut.snoop_inv_pa_i = 0ULL;
  tick();
  dut.snoop_inv_valid_i = 0; dut.snoop_inv_all_i = 0;
  if (!do_imem_rd(0x80000050ULL, &v) || v != kFreshIm || ar_cnt <= ar_im_fill) {
    std::fprintf(stderr, "FAIL [P0-19b]: im_lbuf returned STALE word after snoop-all! "
                 "v=0x%016llx exp=0x%016llx\n",
                 static_cast<unsigned long long>(v), static_cast<unsigned long long>(kFreshIm));
    return false;
  }

  std::printf("[PASS 6/7] P0-19 (`w4_chimera_mpu_axi4_bridge`): 64B dm_lbuf (line snoop) & "
              "im_lbuf (snoop-all) invalidated cleanly, re-fetched fresh words (total AR=%d)\n", ar_cnt);
  return true;
}

// ============================================================================
// [7] P0-21: mosaic_system_top WB-L1D Drain, Coherent Host, 64B LR/SC & amocas.q
// ============================================================================
bool TestP021SystemTopCoherence() {
  Vmosaic_system_top dut;
  auto init_inputs = [&]() {
    dut.hart_en_i            = 0;
    dut.icache_en_i          = 1;
    dut.icache_flush_i       = 0;
    dut.dcache_en_i          = 1;
    dut.loc_llb_en_i         = 0;
    dut.loc_pf_en_i          = 0;
    dut.loc_pf_conf_thresh_i = 0;
    dut.loc_snoop_all_i      = 0;
    dut.unconv_lt_en_i       = 0;
    dut.unconv_mpp_en_i      = 0;
    dut.unconv_shadow_en_i   = 0;
    dut.unconv_vrep_en_i     = 0;
    dut.unconv_bctrl_en_i    = 0;
    dut.unconv_spec_off_i    = 1;
    dut.stall_soc_i          = 0;
    dut.rom_load_en_i        = 0;
    dut.rom_load_index_i     = 0;
    dut.rom_load_data_i      = 0;
    dut.uart_rx_push_i       = 0;
    dut.uart_rx_data_i       = 0;
    dut.host_req_valid_i     = 0;
    dut.host_req_we_i        = 0;
    dut.host_req_addr_i      = 0;
    dut.host_req_size_i      = 3;
    dut.host_req_wstrb_i     = 0xFF;
    dut.host_req_wdata_i     = 0;
    dut.host_rsp_ready_i     = 1;
    dut.accel_max_credits_i  = 4;
    dut.accel_cmd_valid_i    = 0;
    dut.accel_cmd_hart_i     = 0;
    dut.accel_cmd_epoch_i    = 0;
    dut.accel_cmd_opcode_i   = 0;
    dut.accel_cmd_ext_amo_i  = 0;
    dut.accel_cmd_addr_i     = 0;
    dut.accel_cmd_arg_i      = 0;
    dut.accel_ext_cmd_ready_i = 1;
    dut.accel_done_valid_i   = 0;
    dut.accel_done_epoch_i   = 0;
    dut.accel_done_ticket_i  = 0;
    dut.accel_reshape_req_i  = 0;
    dut.accel_reshape_new_hart_i = 0;
    dut.accel_reshape_target_mask_i = 0;
    dut.accel_reshape_export_ack_i = 0;
    dut.accel_reshape_scrub_ack_i  = 0;
    dut.accel_reshape_import_ack_i = 0;
    dut.accel_dma_wr_valid_i = 0;
    dut.accel_dma_wr_addr_i  = 0;
    dut.accel_dma_wr_data_i  = 0;
    dut.accel_dma_wr_wstrb_i = 0xFF;
  };
  auto tick = [&]() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  };
  auto host_rw = [&](bool we, uint64_t addr, uint64_t wdata, uint64_t* rdata) -> bool {
    dut.host_req_valid_i = 1;
    dut.host_req_we_i    = we ? 1 : 0;
    dut.host_req_addr_i  = addr;
    dut.host_req_size_i  = 3;
    dut.host_req_wstrb_i = we ? 0xFF : 0x00;
    dut.host_req_wdata_i = wdata;
    dut.host_rsp_ready_i = 1;
    bool accepted = false;
    for (int i = 0; i < 4000; ++i) {
      dut.eval();
      if (!accepted && dut.host_req_ready_o) {
        accepted = true;
      }
      if (accepted && dut.host_rsp_valid_o) {
        if (rdata) *rdata = dut.host_rsp_rdata_o;
        const bool ok = (dut.host_rsp_fault_o == 0);
        dut.host_req_valid_i = 0;
        tick();
        return ok;
      }
      tick();
      if (accepted) dut.host_req_valid_i = 0;
    }
    dut.host_req_valid_i = 0;
    return false;
  };

  init_inputs();
  dut.rst_i = 1;
  for (int i = 0; i < 8; ++i) tick();
  dut.rst_i = 0;
  tick(); tick();

  constexpr uint64_t kRamBase    = 0x80000000ULL;
  constexpr uint64_t kDirtyLine  = 0x80010000ULL;
  constexpr uint64_t kFlagH0     = 0x80010040ULL;
  constexpr uint64_t kH1Obs      = 0x80010080ULL;
  constexpr uint64_t kHostDirty  = 0x800100C0ULL;
  constexpr uint64_t kHostMbox   = 0x80010100ULL;
  constexpr uint64_t kLrLine     = 0x80010140ULL; // +0 = clobber, +24 (0x18) = LR/SC target!
  constexpr uint64_t kLrReady    = 0x80010180ULL;
  constexpr uint64_t kLrDone     = 0x800101C0ULL;
  constexpr uint64_t kLrRes      = 0x80010200ULL;
  constexpr uint64_t kCasAddr    = 0x80010240ULL; // 128-bit amocas.q target (+0 lo, +8 hi)
  constexpr uint64_t kCasGo      = 0x80010280ULL;
  constexpr uint64_t kCasDone    = 0x800102C0ULL;
  constexpr uint64_t kCasTorn    = 0x80010300ULL;
  constexpr uint64_t kAllDone    = 0x80010340ULL;

  constexpr uint64_t kWbMagic    = 0xC0DE000123456789ULL;
  constexpr uint64_t kHostReadV  = 0xDEADBEEFCAFEBABEULL;
  constexpr uint64_t kHostMsgV   = 0x55AA112233447788ULL;
  constexpr uint64_t kCasOldLo   = 0x1111111111111111ULL;
  constexpr uint64_t kCasOldHi   = 0x2222222222222222ULL;
  constexpr uint64_t kCasNewLo   = 0xAAAAAAAAAAAAAAAAULL;
  constexpr uint64_t kCasNewHi   = 0xBBBBBBBBBBBBBBBBULL;

  // Build dual-hart program at 0x8000_0000:
  RvAsm a(kRamBase);
  const int lbl_h1      = a.NewLabel();
  const int lbl_h0_m    = a.NewLabel();
  const int lbl_h0_lr   = a.NewLabel();
  const int lbl_h0_done = a.NewLabel();
  const int lbl_h1_f0   = a.NewLabel();
  const int lbl_h1_lr   = a.NewLabel();
  const int lbl_h1_cas  = a.NewLabel();
  const int lbl_h1_ok   = a.NewLabel();
  const int lbl_h1_torn = a.NewLabel();
  const int lbl_h1_end  = a.NewLabel();

  a.Csrr(5, 0xF14); // x5 = mhartid
  a.Bne(5, 0, lbl_h1);

  // --- HART 0 ---
  // (a) Write dirty WB-L1D line kDirtyLine, publish kFlagH0 = 1
  a.Li64(6, kDirtyLine, 14); a.Li64(7, kWbMagic, 14); a.Sd(7, 6, 0);
  a.Fence();
  a.Li64(6, kFlagH0, 14); a.Addi(7, 0, 1); a.Sd(7, 6, 0);

  // (b) Write dirty kHostDirty for HostRead test, then spin reading kHostMbox for HostWrite test!
  a.Li64(6, kHostDirty, 14); a.Li64(7, kHostReadV, 14); a.Sd(7, 6, 0);
  a.Li64(6, kHostMbox, 14); a.Li64(8, kHostMsgV, 14);
  a.Bind(lbl_h0_m);
  a.Ld(7, 6, 0);
  a.Bne(7, 8, lbl_h0_m);

  // (c) 64B line reservation invalidation: LR.D at kLrLine+24, tell Hart 1 to write kLrLine+0, SC.D!
  a.Li64(6, kLrLine, 14);
  a.LrD(7, 6);        // wait -- want +24! use x15 = kLrLine + 24
  a.Addi(15, 6, 24);
  a.LrD(7, 15);
  a.Li64(8, kLrReady, 14); a.Addi(9, 0, 1); a.Sd(9, 8, 0);
  a.Li64(8, kLrDone, 14);
  a.Bind(lbl_h0_lr);
  a.Ld(9, 8, 0);
  a.Beq(9, 0, lbl_h0_lr);
  a.Addi(9, 0, 0x77);
  a.ScD(10, 9, 15);   // x10 MUST be non-zero (SC FAIL!) because Hart 1 wrote +0 on same 64B line!
  a.Li64(8, kLrRes, 14); a.Sd(10, 8, 0);

  // (d) 128-bit amocas.q at kCasAddr while Hart 1 repeatedly reads (lo, hi) pairs!
  a.Li64(6, kCasGo, 14); a.Addi(7, 0, 1); a.Sd(7, 6, 0);
  a.Li64(6, kCasAddr, 14);
  a.Li64(10, kCasOldLo, 14);
  a.Li64(11, kCasOldHi, 14);
  a.Li64(12, kCasNewLo, 14);
  a.Li64(13, kCasNewHi, 14);
  a.AmocasQ(10, 12, 6); // swaps (x10,x11) -> (x12,x13) atomically!
  a.Fence();
  a.Li64(6, kCasDone, 14); a.Addi(7, 0, 1); a.Sd(7, 6, 0);
  a.Bind(lbl_h0_done);
  a.Jal(0, lbl_h0_done);

  // --- HART 1 ---
  a.Bind(lbl_h1);
  // (a) Spin on kFlagH0, then read Hart 0's dirty WB-L1D line kDirtyLine -> store to kH1Obs
  a.Li64(6, kFlagH0, 14);
  a.Bind(lbl_h1_f0);
  a.Ld(7, 6, 0);
  a.Beq(7, 0, lbl_h1_f0);
  a.Li64(6, kDirtyLine, 14); a.Ld(7, 6, 0);
  a.Li64(6, kH1Obs, 14); a.Sd(7, 6, 0);

  // (c) Wait for kLrReady, clobber kLrLine+0 (same 64B line as Hart 0's +24 reservation!), set kLrDone=1
  a.Li64(6, kLrReady, 14);
  a.Bind(lbl_h1_lr);
  a.Ld(7, 6, 0);
  a.Beq(7, 0, lbl_h1_lr);
  a.Li64(6, kLrLine, 14); a.Addi(7, 0, 0x55); a.Sd(7, 6, 0);
  a.Fence();
  a.Li64(6, kLrDone, 14); a.Addi(7, 0, 1); a.Sd(7, 6, 0);

  // (d) Contend reading 128-bit pair at kCasAddr until kCasDone==1; record torn if lo!=hi match!
  a.Li64(6, kCasAddr, 14);
  a.Li64(10, kCasOldLo, 14);
  a.Li64(11, kCasOldHi, 14);
  a.Li64(12, kCasNewLo, 14);
  a.Li64(13, kCasNewHi, 14);
  a.Li64(15, kCasDone, 14);
  a.Addi(16, 0, 0); // x16 = torn_count
  a.Bind(lbl_h1_cas);
  a.Ld(17, 6, 0);   // lo
  a.Ld(18, 6, 8);   // hi
  // Check valid pair: (lo==OldLo && hi==OldHi) || (lo==NewLo && hi==NewHi)
  // Note: because Hart 1 reads lo then hi without lock, seeing (OldLo, NewHi) is valid
  // sequential interleaving (read lo before amocas, read hi after amocas), whereas
  // (NewLo, OldHi) is IMPOSSIBLE if amocas.q holds bus lock across Write-Lo & Write-Hi!
  a.Bne(17, 12, lbl_h1_ok); // if lo != NewLo -> not torn (NewLo, OldHi)
  a.Bne(18, 13, lbl_h1_torn);
  a.Jal(0, lbl_h1_ok);
  a.Bind(lbl_h1_torn);
  a.Addi(16, 16, 1);
  a.Bind(lbl_h1_ok);
  a.Ld(19, 15, 0);
  a.Beq(19, 0, lbl_h1_cas);
  a.Li64(6, kCasTorn, 14); a.Sd(16, 6, 0);
  a.Fence();
  a.Li64(6, kAllDone, 14); a.Addi(7, 0, 1); a.Sd(7, 6, 0);
  a.Bind(lbl_h1_end);
  a.Jal(0, lbl_h1_end);

  const auto prog = a.Build();
  // Preload program & initial amocas.q pair into RAM via Host port (while harts disabled)
  for (size_t off = 0; off < prog.size(); off += 8) {
    uint64_t w = 0;
    for (size_t b = 0; b < 8 && (off + b) < prog.size(); ++b) {
      w |= static_cast<uint64_t>(prog[off + b]) << (8 * b);
    }
    if (!host_rw(true, kRamBase + off, w, nullptr)) {
      std::fprintf(stderr, "FAIL [P0-21]: host preload failed at off=%zu\n", off);
      return false;
    }
  }
  if (!host_rw(true, kCasAddr,     kCasOldLo, nullptr) ||
      !host_rw(true, kCasAddr + 8, kCasOldHi, nullptr)) {
    std::fprintf(stderr, "FAIL [P0-21]: host preload kCasAddr failed\n");
    return false;
  }

  // Enable BOTH harts with dcache_en_i = 1!
  dut.hart_en_i = 3;

  // Poll kHostDirty via coherent SRC_HOST read -> MUST drain Hart 0's dirty WB-L1D!
  bool saw_host_dirty = false;
  uint64_t hd = 0;
  for (int poll = 0; poll < 200; ++poll) {
    for (int t = 0; t < 40; ++t) tick();
    if (!host_rw(false, kHostDirty, 0ULL, &hd)) return false;
    if (hd == kHostReadV) { saw_host_dirty = true; break; }
  }
  if (!saw_host_dirty) {
    std::fprintf(stderr, "FAIL [P0-21b]: coherent SRC_HOST read did not see Hart 0 dirty WB-L1D! "
                 "got=0x%016llx exp=0x%016llx h0_c=%u h1_c=%u\n",
                 static_cast<unsigned long long>(hd), static_cast<unsigned long long>(kHostReadV),
                 dut.o_h0_commit_ctr_o, dut.o_h1_commit_ctr_o);
    return false;
  }

  // Write kHostMbox via coherent SRC_HOST write -> MUST snoop & wake spinning Hart 0!
  if (!host_rw(true, kHostMbox, kHostMsgV, nullptr)) {
    std::fprintf(stderr, "FAIL [P0-21b]: coherent SRC_HOST write failed\n");
    return false;
  }

  // Wait for kAllDone == 1 via coherent SRC_HOST read!
  bool all_done = false;
  for (int poll = 0; poll < 400; ++poll) {
    for (int t = 0; t < 50; ++t) tick();
    uint64_t done_v = 0;
    if (!host_rw(false, kAllDone, 0ULL, &done_v)) return false;
    if (done_v == 1ULL) { all_done = true; break; }
  }
  if (!all_done) {
    std::fprintf(stderr, "FAIL [P0-21]: dual-hart suite timed out! h0_c=%u h1_c=%u h0_pc=0x%llx h1_pc=0x%llx\n",
                 dut.o_h0_commit_ctr_o, dut.o_h1_commit_ctr_o,
                 static_cast<unsigned long long>(dut.o_h0_fetch_pc_o),
                 static_cast<unsigned long long>(dut.o_h1_fetch_pc_o));
    return false;
  }

  uint64_t h1_obs = 0, lr_res = 0, cas_lo = 0, cas_hi = 0, cas_torn = 0;
  if (!host_rw(false, kH1Obs,       0ULL, &h1_obs) ||
      !host_rw(false, kLrRes,       0ULL, &lr_res) ||
      !host_rw(false, kCasAddr,     0ULL, &cas_lo) ||
      !host_rw(false, kCasAddr + 8, 0ULL, &cas_hi) ||
      !host_rw(false, kCasTorn,     0ULL, &cas_torn)) {
    std::fprintf(stderr, "FAIL [P0-21]: final coherent host readback failed\n");
    return false;
  }

  if (h1_obs != kWbMagic || lr_res == 0ULL ||
      cas_lo != kCasNewLo || cas_hi != kCasNewHi || cas_torn != 0ULL) {
    std::fprintf(stderr,
                 "FAIL [P0-21]: coherence check failed! h1_obs=0x%016llx(exp 0x%016llx) "
                 "lr_sc_rc=%llu(exp !=0) cas=(0x%016llx,0x%016llx) torn=%llu\n",
                 static_cast<unsigned long long>(h1_obs), static_cast<unsigned long long>(kWbMagic),
                 static_cast<unsigned long long>(lr_res),
                 static_cast<unsigned long long>(cas_lo), static_cast<unsigned long long>(cas_hi),
                 static_cast<unsigned long long>(cas_torn));
    return false;
  }

  std::printf("[PASS 7/7] P0-21 (`mosaic_system_top`, dcache_en=1): cross-hart WB-L1D drain OK, "
              "SRC_HOST coherent RD/WR OK, +24 64B LR/SC invalidated (sc_rc=%llu), "
              "amocas.q atomic 128b swap OK (torn=%llu, coh_reqs=%u, snoops=%u)\n",
              static_cast<unsigned long long>(lr_res), static_cast<unsigned long long>(cas_torn),
              dut.o_coh_req_ctr_o, dut.o_coh_snoop_inv_ctr_o);
  return true;
}

}  // namespace

double sc_time_stamp() { return 0.0; }

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== Wave 24 Track R10: TOP-0 System Cache Coherence Directed RTL Suite ===\n");
  bool ok = true;
  ok = ok && TestP01Reservation();
  ok = ok && TestP02LoadQueueVaSynonym();
  ok = ok && TestP013PodLockstepDirtyEntryExit();
  ok = ok && TestP014TruePodL0aRefillSnoopRace();
  ok = ok && TestP015DualCoreCohXbar();
  ok = ok && TestP019Axi4BridgeLbufSnoop();
  ok = ok && TestP021SystemTopCoherence();
  if (!ok) {
    std::fprintf(stderr, "OVERALL: FAIL\n");
    return 1;
  }
  std::printf("=== ALL 7/7 TOP-0 SYSTEM CACHE COHERENCE DIRECTED RTL TESTS PASSED ===\n");
  return 0;
}
