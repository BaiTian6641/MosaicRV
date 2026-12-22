// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w26_mul_bpu_unit.cpp -- Wave 26 Track A Unit Verification Suite
//   W26-2: True II=1 3-Stage Pipelined 64x64 Multiplier (`mosaic_muldiv`,
//          `mosaic_md_unit`) — 100k+ random & corner MUL*/DIV*/MAC/pflush/DIEL
//   W26-4: 512/1024-Entry 2-Way SRAM BTB + RAS=32 + TAGE/LP/ITTAGE Hardening
//          (`mosaic_predictor` under BOTH SYNC_PRED_SRAM=0 and SYNC_PRED_SRAM=1)
//
// Compile modes (single C++ harness, zero extra RTL wrapper files):
//   -DTB_W26_MULDIV_MODE  : top `Vmosaic_muldiv` (PIPE_MUL_EN=1)
//   -DTB_W26_MD_UNIT_MODE : top `Vmosaic_md_unit`
//   -DTB_W26_PRED_MODE    : top `Vmosaic_predictor`
//                           (-DTB_BTB_ENTRIES=N -DTB_RAS_ENTRIES=M
//                            -DTB_SYNC_PRED_SRAM=0|1 -DTB_ENABLE_TAGE=0|1)
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include <verilated.h>

#if defined(TB_W26_MULDIV_MODE)
#include "Vmosaic_muldiv.h"
#elif defined(TB_W26_MD_UNIT_MODE)
#include "Vmosaic_md_unit.h"
#elif defined(TB_W26_PRED_MODE)
#include "Vmosaic_predictor.h"
#else
#error "Define TB_W26_MULDIV_MODE, TB_W26_MD_UNIT_MODE, or TB_W26_PRED_MODE"
#endif

namespace {

uint64_t g_checks = 0;
uint64_t g_errors = 0;

void Check(bool ok, const std::string& msg) {
  ++g_checks;
  if (!ok) {
    ++g_errors;
    if (g_errors <= 25) {
      std::fprintf(stderr, "FAIL [tb_w26_mul_bpu_unit]: %s\n", msg.c_str());
    }
  }
}

struct Rng64 {
  uint64_t s = 0x26C0FFEE9E3779B9ULL;
  uint64_t Next() {
    uint64_t x = s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    s = x;
    return x * 0x2545F4914F6CDD1DULL;
  }
  uint64_t NextInteresting() {
    uint32_t k = static_cast<uint32_t>(Next() & 0x1Fu);
    switch (k) {
      case 0:  return 0ULL;
      case 1:  return 1ULL;
      case 2:  return ~0ULL;
      case 3:  return 0x8000000000000000ULL;
      case 4:  return 0x7FFFFFFFFFFFFFFFULL;
      case 5:  return 0x0000000080000000ULL;
      case 6:  return 0x000000007FFFFFFFULL;
      case 7:  return 0x00000000FFFFFFFFULL;
      case 8:  return 0xFFFFFFFF80000000ULL;
      case 9:  return 0xFFFFFFFF00000000ULL;
      case 10: return 1ULL << (Next() & 63u);
      case 11: return -(1ULL << (Next() & 63u));
      default: return Next();
    }
  }
};

// RV64M md_op_e encodings from rtl/core/mosaic_pkg.sv
constexpr uint8_t MD_MUL    = 0;
constexpr uint8_t MD_MULH   = 1;
constexpr uint8_t MD_MULHSU = 2;
constexpr uint8_t MD_MULHU  = 3;
constexpr uint8_t MD_DIV    = 4;
constexpr uint8_t MD_DIVU   = 5;
constexpr uint8_t MD_REM    = 6;
constexpr uint8_t MD_REMU   = 7;

uint64_t RefMulDiv(uint8_t op, bool w, uint64_t a, uint64_t b) {
  if (w) {
    int32_t sa = static_cast<int32_t>(static_cast<uint32_t>(a));
    int32_t sb = static_cast<int32_t>(static_cast<uint32_t>(b));
    uint32_t ua = static_cast<uint32_t>(a);
    uint32_t ub = static_cast<uint32_t>(b);
    int32_t r = 0;
    switch (op) {
      case MD_MUL:
        r = static_cast<int32_t>(ua * ub);
        break;
      case MD_DIV:
        if (ub == 0) r = -1;
        else if (sa == INT32_MIN && sb == -1) r = INT32_MIN;
        else r = sa / sb;
        break;
      case MD_DIVU:
        r = (ub == 0) ? static_cast<int32_t>(0xFFFFFFFFu)
                      : static_cast<int32_t>(ua / ub);
        break;
      case MD_REM:
        if (ub == 0) r = sa;
        else if (sa == INT32_MIN && sb == -1) r = 0;
        else r = sa % sb;
        break;
      case MD_REMU:
        r = (ub == 0) ? static_cast<int32_t>(ua)
                      : static_cast<int32_t>(ua % ub);
        break;
      default:
        r = 0;
        break;
    }
    return static_cast<uint64_t>(static_cast<int64_t>(r));
  }
  switch (op) {
    case MD_MUL: {
      return a * b;
    }
    case MD_MULH: {
      __int128 p = static_cast<__int128>(static_cast<int64_t>(a)) *
                   static_cast<__int128>(static_cast<int64_t>(b));
      return static_cast<uint64_t>(static_cast<unsigned __int128>(p) >> 64);
    }
    case MD_MULHSU: {
      __int128 p = static_cast<__int128>(static_cast<int64_t>(a)) *
                   static_cast<__int128>(static_cast<unsigned __int128>(b));
      return static_cast<uint64_t>(static_cast<unsigned __int128>(p) >> 64);
    }
    case MD_MULHU: {
      unsigned __int128 p = static_cast<unsigned __int128>(a) *
                            static_cast<unsigned __int128>(b);
      return static_cast<uint64_t>(p >> 64);
    }
    case MD_DIV: {
      int64_t sa = static_cast<int64_t>(a);
      int64_t sb = static_cast<int64_t>(b);
      if (b == 0) return ~0ULL;
      if (sa == INT64_MIN && sb == -1) return static_cast<uint64_t>(INT64_MIN);
      return static_cast<uint64_t>(sa / sb);
    }
    case MD_DIVU: {
      if (b == 0) return ~0ULL;
      return a / b;
    }
    case MD_REM: {
      int64_t sa = static_cast<int64_t>(a);
      int64_t sb = static_cast<int64_t>(b);
      if (b == 0) return a;
      if (sa == INT64_MIN && sb == -1) return 0ULL;
      return static_cast<uint64_t>(sa % sb);
    }
    case MD_REMU: {
      if (b == 0) return a;
      return a % b;
    }
    default:
      return 0ULL;
  }
}

#if defined(TB_W26_MULDIV_MODE)
// ============================================================================
// MODE 1: mosaic_muldiv (PIPE_MUL_EN=1) — 100k+ random/corner + DIEL + kill
// ============================================================================
struct MulDivHarness {
  std::unique_ptr<Vmosaic_muldiv> dut;
  uint64_t cyc = 0;

  MulDivHarness() : dut(std::make_unique<Vmosaic_muldiv>()) {}

  void Reset() {
    dut->clk_i           = 0;
    dut->rst_i           = 1;
    dut->req_valid_i     = 0;
    dut->req_op_i        = MD_MUL;
    dut->req_w_i         = 0;
    dut->req_a_i         = 0;
    dut->req_b_i         = 0;
    dut->req_rob_index_i = 0;
    dut->req_rob_gen_i   = 0;
    dut->req_uop_index_i = 0;
    dut->flush_i         = 0;
    dut->res_ready_i     = 1;
    dut->fast_mul_en_i   = 1;
    dut->pipe_kill_i     = 0;
    for (int i = 0; i < 3; ++i) Step();
    dut->rst_i = 0;
    dut->fast_mul_en_i = 1;
    dut->res_ready_i   = 1;
    dut->pipe_kill_i   = 0;
    dut->eval();
  }

  void Step() {
    dut->eval();
    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();
    ++cyc;
  }
};

struct MulItem {
  uint64_t expected;
  uint64_t issue_cyc;
  uint8_t  rob_idx;
  uint8_t  rob_gen;
  uint8_t  uop_idx;
};

int RunMulDivTests() {
  MulDivHarness h;
  Rng64 rng;

  // ---- Test 1: Corner Grid + 100,000 Back-to-Back II=1 Streaming Multiplies
  // Strictly verifies:
  //   * II=1 acceptance every cycle (req_ready_o == 1 for 100% of cycles)
  //   * Exact constant 3-cycle DIEL latency for ALL operands (zeros & dense!)
  //   * Exact 64x64 / 32x32 result for MUL, MULH, MULHSU, MULHU, MULW
  //   * Exact (rob_index, rob_gen, uop_index) tag propagation & counter conservation
  h.Reset();
  const uint64_t corners[] = {
      0ULL, 1ULL, 2ULL, 3ULL, ~0ULL, static_cast<uint64_t>(-2LL),
      0x7FFFFFFFULL, 0x80000000ULL, 0xFFFFFFFFULL,
      0x7FFFFFFFFFFFFFFFULL, 0x8000000000000000ULL,
      0x5555555555555555ULL, 0xAAAAAAAAAAAAAAAAULL,
      0x0000000100000000ULL, 0xFFFFFFFF00000000ULL
  };
  constexpr size_t kNumCorners = sizeof(corners) / sizeof(corners[0]);
  struct Vec { uint8_t op; bool w; uint64_t a; uint64_t b; };
  std::vector<Vec> stream;
  stream.reserve(kNumCorners * kNumCorners * 5 + 100000);
  const std::pair<uint8_t, bool> mul_ops[5] = {
      {MD_MUL, false}, {MD_MULH, false}, {MD_MULHSU, false},
      {MD_MULHU, false}, {MD_MUL, true}
  };
  for (size_t i = 0; i < kNumCorners; ++i) {
    for (size_t j = 0; j < kNumCorners; ++j) {
      for (const auto& ow : mul_ops) {
        stream.push_back({ow.first, ow.second, corners[i], corners[j]});
      }
    }
  }
  for (int i = 0; i < 100000; ++i) {
    auto ow = mul_ops[rng.Next() % 5];
    stream.push_back({ow.first, ow.second, rng.NextInteresting(), rng.NextInteresting()});
  }

  std::deque<MulItem> inflight;
  size_t issued = 0;
  size_t completed = 0;
  uint64_t ready_cycles = 0;
  h.dut->fast_mul_en_i = 1;
  h.dut->res_ready_i   = 1;
  h.dut->flush_i       = 0;
  h.dut->pipe_kill_i   = 0;

  while (completed < stream.size()) {
    bool send = (issued < stream.size());
    if (send) {
      h.dut->req_valid_i     = 1;
      h.dut->req_op_i        = stream[issued].op;
      h.dut->req_w_i         = stream[issued].w ? 1 : 0;
      h.dut->req_a_i         = stream[issued].a;
      h.dut->req_b_i         = stream[issued].b;
      h.dut->req_rob_index_i = static_cast<uint8_t>(issued & 0x3Fu);
      h.dut->req_rob_gen_i   = static_cast<uint8_t>((issued >> 6) & 0x7Fu);
      h.dut->req_uop_index_i = static_cast<uint8_t>(issued & 0x7u);
    } else {
      h.dut->req_valid_i = 0;
    }
    h.dut->eval();

    if (send) {
      // II=1 contract: with res_ready_i=1 and no flush, req_ready_o MUST be 1
      if (h.dut->req_ready_o) ++ready_cycles;
      Check(h.dut->req_ready_o == 1, "II=1 req_ready_o dropped during unstalled MUL stream");
      inflight.push_back({
          RefMulDiv(stream[issued].op, stream[issued].w, stream[issued].a, stream[issued].b),
          h.cyc,
          static_cast<uint8_t>(issued & 0x3Fu),
          static_cast<uint8_t>((issued >> 6) & 0x7Fu),
          static_cast<uint8_t>(issued & 0x7u)
      });
      ++issued;
    }

    if (h.dut->res_valid_o) {
      Check(!inflight.empty(), "Spurious res_valid_o with empty inflight queue");
      if (!inflight.empty()) {
        const MulItem exp = inflight.front();
        inflight.pop_front();
        const uint64_t lat = h.cyc - exp.issue_cyc;
        Check(lat == 3, "DIEL violation: expected constant 3-cycle latency, got " + std::to_string(lat));
        Check(h.dut->res_data_o == exp.expected,
              "MUL mismatch at idx=" + std::to_string(completed));
        Check(h.dut->res_rob_index_o == exp.rob_idx, "rob_index mismatch");
        Check(h.dut->res_rob_gen_o == exp.rob_gen, "rob_gen mismatch");
        Check(h.dut->res_uop_index_o == exp.uop_idx, "uop_index mismatch");
        ++completed;
      }
    }

    h.Step();
    // Exact counter conservation every cycle
    Check(h.dut->o_accepted_ctr ==
          h.dut->o_completed_ctr + h.dut->o_cancelled_ctr + static_cast<uint32_t>(inflight.size()),
          "Counter conservation mismatch in II=1 stream");
  }
  Check(ready_cycles == stream.size(), "Not all streamed multiplies achieved II=1");
  Check(h.dut->o_busy == 0, "o_busy stuck high after II=1 drain");
  std::printf("PASS [muldiv.ii1_stream]: %zu corner+random MUL* ops, 100%% II=1, exact 3-cycle DIEL\n",
              stream.size());

  // ---- Test 2: 5,000-cycle Random Backpressure + Flush + Per-Stage pipe_kill_i
  h.Reset();
  struct Slot {
    bool valid = false;
    uint64_t data = 0;
    uint8_t rob = 0, gen = 0, uop = 0;
  };
  Slot g[3];
  uint32_t g_acc = 0, g_cmp = 0, g_can = 0, g_kres = 0;
  for (int cyc = 0; cyc < 5000; ++cyc) {
    bool req_v = (rng.Next() & 3u) != 0;
    auto ow = mul_ops[rng.Next() % 5];
    uint64_t a = rng.NextInteresting();
    uint64_t b = rng.NextInteresting();
    uint8_t rob = static_cast<uint8_t>(rng.Next() & 0x3Fu);
    uint8_t gen = static_cast<uint8_t>(rng.Next() & 0x7Fu);
    uint8_t uop = static_cast<uint8_t>(rng.Next() & 0x7u);
    bool rdy = (rng.Next() & 3u) != 0;
    bool fl  = (rng.Next() & 31u) == 0;
    uint8_t pk = ((rng.Next() & 15u) == 0) ? static_cast<uint8_t>(rng.Next() & 7u) : 0;

    h.dut->fast_mul_en_i   = 1;
    h.dut->req_valid_i     = req_v ? 1 : 0;
    h.dut->req_op_i        = ow.first;
    h.dut->req_w_i         = ow.second ? 1 : 0;
    h.dut->req_a_i         = a;
    h.dut->req_b_i         = b;
    h.dut->req_rob_index_i = rob;
    h.dut->req_rob_gen_i   = gen;
    h.dut->req_uop_index_i = uop;
    h.dut->res_ready_i     = rdy ? 1 : 0;
    h.dut->flush_i         = fl ? 1 : 0;
    h.dut->pipe_kill_i     = pk;
    h.dut->eval();

    bool g_res_v = !fl && g[2].valid && !(pk & 4);
    bool g_res_f = g_res_v && rdy;
    bool g_adv   = !g[2].valid || (pk & 4) || g_res_f;
    bool g_req_r = !fl && g_adv;
    bool g_req_f = req_v && g_req_r;

    Check(h.dut->req_ready_o == (g_req_r ? 1 : 0), "Stress req_ready_o mismatch");
    Check(h.dut->res_valid_o == (g_res_v ? 1 : 0), "Stress res_valid_o mismatch");
    if (g_res_v) {
      Check(h.dut->res_data_o == g[2].data, "Stress res_data_o mismatch");
      Check(h.dut->res_rob_index_o == g[2].rob, "Stress rob mismatch");
      Check(h.dut->res_rob_gen_o == g[2].gen, "Stress gen mismatch");
      Check(h.dut->res_uop_index_o == g[2].uop, "Stress uop mismatch");
    }
    Check(h.dut->o_accepted_ctr == g_acc, "Stress o_accepted_ctr mismatch");
    Check(h.dut->o_completed_ctr == g_cmp, "Stress o_completed_ctr mismatch");
    Check(h.dut->o_cancelled_ctr == g_can, "Stress o_cancelled_ctr mismatch");
    Check(h.dut->o_killed_res_ctr == g_kres, "Stress o_killed_res_ctr mismatch");

    // Advance golden model
    if (g_req_f) ++g_acc;
    if (g_res_f) ++g_cmp;
    if (fl) {
      g_can += (g[0].valid ? 1 : 0) + (g[1].valid ? 1 : 0) + (g[2].valid ? 1 : 0);
      g_kres += g[2].valid ? 1 : 0;
      g[0].valid = g[1].valid = g[2].valid = false;
    } else {
      bool pk0 = g[0].valid && (pk & 1);
      bool pk1 = g[1].valid && (pk & 2);
      bool pk2 = g[2].valid && (pk & 4);
      g_can  += (pk0 ? 1 : 0) + (pk1 ? 1 : 0) + (pk2 ? 1 : 0);
      g_kres += pk2 ? 1 : 0;
      if (g_adv) {
        g[2] = (g[1].valid && !(pk & 2)) ? g[1] : Slot{};
        g[1] = (g[0].valid && !(pk & 1)) ? g[0] : Slot{};
        if (g_req_f) {
          g[0] = {true, RefMulDiv(ow.first, ow.second, a, b), rob, gen, uop};
        } else {
          g[0] = Slot{};
        }
      } else {
        if (pk1) g[1].valid = false;
        if (pk0) g[0].valid = false;
      }
    }
    h.Step();
  }
  std::printf("PASS [muldiv.backpressure_flush_kill]: 5,000 random stall/flush/pipe_kill cycles exact\n");

  // ---- Test 3: Mixed Pipelined MUL + Iterative DIV/REM (zero collision) ----
  h.Reset();
  h.dut->fast_mul_en_i = 1;
  h.dut->res_ready_i   = 1;
  h.dut->flush_i       = 0;
  h.dut->pipe_kill_i   = 0;
  const std::pair<uint8_t, bool> div_ops[8] = {
      {MD_DIV, false}, {MD_DIVU, false}, {MD_REM, false}, {MD_REMU, false},
      {MD_DIV, true},  {MD_DIVU, true},  {MD_REM, true},  {MD_REMU, true}
  };
  for (int i = 0; i < 400; ++i) {
    // Launch 2 back-to-back MULs, then immediately present a DIV (must wait for drain!)
    std::deque<uint64_t> exp_q;
    for (int m = 0; m < 2; ++m) {
      auto ow = mul_ops[rng.Next() % 5];
      uint64_t a = rng.NextInteresting(), b = rng.NextInteresting();
      h.dut->req_valid_i = 1; h.dut->req_op_i = ow.first; h.dut->req_w_i = ow.second ? 1 : 0;
      h.dut->req_a_i = a; h.dut->req_b_i = b;
      h.dut->eval();
      Check(h.dut->req_ready_o == 1, "Mixed MUL->DIV: MUL not accepted at II=1");
      exp_q.push_back(RefMulDiv(ow.first, ow.second, a, b));
      h.Step();
    }
    auto dow = div_ops[i % 8];
    uint64_t da = (i < 16) ? corners[i % kNumCorners] : rng.NextInteresting();
    uint64_t db = (i < 16) ? corners[(i * 3) % kNumCorners] : rng.NextInteresting();
    uint64_t dexp = RefMulDiv(dow.first, dow.second, da, db);
    bool div_accepted = false;
    bool div_done = false;
    for (int guard = 0; guard < 120 && !div_done; ++guard) {
      h.dut->req_valid_i = div_accepted ? 0 : 1;
      h.dut->req_op_i    = dow.first;
      h.dut->req_w_i     = dow.second ? 1 : 0;
      h.dut->req_a_i     = da;
      h.dut->req_b_i     = db;
      h.dut->eval();
      if (!div_accepted && h.dut->req_ready_o) {
        // DIV may only be accepted once pipe is empty!
        Check(exp_q.empty(), "DIV accepted while pipelined MUL still in flight!");
        div_accepted = true;
      }
      if (h.dut->res_valid_o) {
        if (!exp_q.empty()) {
          Check(h.dut->res_data_o == exp_q.front(), "Mixed MUL result mismatch");
          exp_q.pop_front();
        } else {
          Check(div_accepted, "DIV result before acceptance");
          Check(h.dut->res_data_o == dexp, "Mixed DIV/REM result mismatch");
          div_done = true;
        }
      }
      h.Step();
    }
    Check(div_done && exp_q.empty(), "Mixed MUL+DIV failed to drain cleanly");
  }
  std::printf("PASS [muldiv.mixed_mul_div]: 400 MUL+DIV/REM transition sequences (0 collision)\n");

  // ---- Test 4: Legacy fast_mul_en_i=0 Constant-Latency DIEL Path ----
  h.Reset();
  h.dut->fast_mul_en_i = 0;
  h.dut->res_ready_i   = 1;
  for (int i = 0; i < 64; ++i) {
    auto ow = mul_ops[i % 5];
    uint64_t a = rng.NextInteresting();
    uint64_t b = rng.NextInteresting();
    uint64_t exp = RefMulDiv(ow.first, ow.second, a, b);
    h.dut->req_valid_i = 1; h.dut->req_op_i = ow.first; h.dut->req_w_i = ow.second ? 1 : 0;
    h.dut->req_a_i = a; h.dut->req_b_i = b;
    h.dut->eval();
    Check(h.dut->req_ready_o == 1, "Legacy MUL not ready in IDLE");
    uint64_t t0 = h.cyc;
    h.Step();
    h.dut->req_valid_i = 0;
    bool got = false;
    for (int g = 0; g < 80 && !got; ++g) {
      h.dut->eval();
      if (h.dut->res_valid_o) {
        uint64_t lat = h.cyc - t0;
        uint64_t exp_lat = ow.second ? 33 : 65;  // 1 accept + 32/64 shift-add steps
        Check(lat == exp_lat, "Legacy DIEL latency mismatch: got " + std::to_string(lat));
        Check(h.dut->res_data_o == exp, "Legacy MUL result mismatch");
        got = true;
      }
      h.Step();
    }
    Check(got, "Legacy MUL timed out");
  }
  std::printf("PASS [muldiv.legacy_diel]: 64 legacy fast_mul_en_i=0 ops bit-exact (65/33 cyc)\n");
  return g_errors ? 1 : 0;
}

#elif defined(TB_W26_MD_UNIT_MODE)
// ============================================================================
// MODE 2: mosaic_md_unit — II=1 MUL + 1/2-dest MAC + selective pflush + DIV
// ============================================================================
template <std::size_t N>
uint64_t ExtractBits(const VlWide<N>& w, int lsb, int width) {
  uint64_t out = 0;
  for (int i = 0; i < width; ++i) {
    int bit = lsb + i;
    uint32_t word = w[bit / 32];
    if ((word >> (bit % 32)) & 1u) out |= (1ULL << i);
  }
  return out;
}

struct WbFields {
  uint64_t value;
  bool     value_valid;
  bool     x0;
  uint16_t dst_gen;
  uint8_t  dst_tag;
  uint8_t  uop_idx;
  uint8_t  rob_gen;
  uint8_t  rob_idx;
};

// The historical standalone invocation builds p3. The SKU runner supplies the
// actual generated identity widths and physical register count for other builds.
#ifndef W26_MD_ROB_W
#define W26_MD_ROB_W 6
#define W26_MD_RGEN_W 7
#define W26_MD_UOP_W 3
#define W26_MD_TAG_W 7
#define W26_MD_PGEN_W 8
#define W26_MD_PRF_ENTRIES 96
#endif
constexpr unsigned kRobMask = (1U << W26_MD_ROB_W) - 1;
constexpr unsigned kRobGenMask = (1U << W26_MD_RGEN_W) - 1;
constexpr unsigned kInputGenMask = (1U << W26_MD_TAG_W) - 1;
static_assert(W26_MD_ROB_W <= 8 && W26_MD_RGEN_W <= 8 && W26_MD_UOP_W <= 8 &&
              W26_MD_TAG_W <= 8 && W26_MD_PGEN_W <= 16, "extend scoreboard ID storage");

template <std::size_t N>
WbFields DecodeWb(const VlWide<N>& w) {
  // RV64 wb_event_t places the identity fields above its value and exception.
  constexpr int dst_gen = 197, dst_tag = dst_gen + W26_MD_PGEN_W;
  constexpr int uop = dst_tag + W26_MD_TAG_W, rob_gen = uop + W26_MD_UOP_W;
  constexpr int rob = rob_gen + W26_MD_RGEN_W;
  WbFields f{};
  f.value       = ExtractBits(w, 131, 64);
  f.value_valid = ExtractBits(w, 195, 1) != 0;
  f.x0          = ExtractBits(w, 196, 1) != 0;
  f.dst_gen     = ExtractBits(w, dst_gen, W26_MD_PGEN_W);
  f.dst_tag     = ExtractBits(w, dst_tag, W26_MD_TAG_W);
  f.uop_idx     = ExtractBits(w, uop, W26_MD_UOP_W);
  f.rob_gen     = ExtractBits(w, rob_gen, W26_MD_RGEN_W);
  f.rob_idx     = ExtractBits(w, rob, W26_MD_ROB_W);
  return f;
}

struct MdUnitHarness {
  std::unique_ptr<Vmosaic_md_unit> dut;
  uint64_t cyc = 0;

  MdUnitHarness() : dut(std::make_unique<Vmosaic_md_unit>()) {}

  void Reset() {
    dut->clk              = 0;
    dut->rst              = 1;
    dut->req_valid        = 0;
    dut->req_op           = MD_MUL;
    dut->req_w            = 0;
    dut->req_a            = 0;
    dut->req_b            = 0;
    dut->req_rob_index    = 0;
    dut->req_rob_gen      = 0;
    dut->req_uop_index    = 0;
    dut->req_dst_tag      = 1;
    dut->req_dst_gen      = 1;
    dut->flush_i          = 0;
    dut->wb_ready         = 1;
    dut->fast_mul_en_i    = 1;
    dut->pflush_valid_i   = 0;
    dut->pflush_head_i    = 0;
    dut->pflush_keep_i    = 0;
    dut->req_mac_valid_i  = 0;
    dut->req_mac_addw_i   = 0;
    dut->req_mac_dst2_v_i = 0;
    dut->req_mac_c_i      = 0;
    dut->req_dst2_tag_i   = 0;
    dut->req_dst2_gen_i   = 0;
    dut->wb2_ready_i      = 1;
    for (int i = 0; i < 3; ++i) Step();
    dut->rst = 0;
    dut->fast_mul_en_i = 1;
    dut->wb_ready      = 1;
    dut->wb2_ready_i   = 1;
    dut->eval();
  }

  void Step() {
    dut->eval();
    dut->clk = 1;
    dut->eval();
    dut->clk = 0;
    dut->eval();
    ++cyc;
  }
};

int RunMdUnitTests() {
  MdUnitHarness h;
  Rng64 rng;
  const std::pair<uint8_t, bool> mul_ops[5] = {
      {MD_MUL, false}, {MD_MULH, false}, {MD_MULHSU, false},
      {MD_MULHU, false}, {MD_MUL, true}
  };

  // ---- Test 1: 20,000 Back-to-Back II=1 Multiplies + 1-dest & 2-dest MAC ----
  h.Reset();
  struct ExpWb {
    uint64_t val1;
    uint64_t val2;
    bool     has_wb2;
    uint8_t  rob, rgen, uop, tag1, gen1, tag2, gen2;
    uint64_t issue_cyc;
  };
  std::deque<ExpWb> q;
  constexpr int kTotal = 20000;
  int issued = 0, completed = 0;
  while (completed < kTotal) {
    bool send = (issued < kTotal);
    if (send) {
      auto ow = mul_ops[rng.Next() % 5];
      uint64_t a = rng.NextInteresting(), b = rng.NextInteresting(), c = rng.NextInteresting();
      bool mac = (ow.first == MD_MUL) && ((rng.Next() & 1u) != 0);
      bool mac_addw = mac && ((rng.Next() & 1u) != 0);
      bool dst2 = mac && ((rng.Next() & 1u) != 0);
      uint8_t rob = issued & kRobMask;
      uint8_t rgen = (issued * 71) & kRobGenMask;
      uint8_t uop = issued & ((1U << W26_MD_UOP_W) - 1);
      uint8_t tag1 = 1 + issued % (W26_MD_PRF_ENTRIES - 1);
      uint8_t gen1 = (issued * 3) & kInputGenMask;
      uint8_t tag2 = 1 + (issued + 17) % (W26_MD_PRF_ENTRIES - 1);
      uint8_t gen2 = (issued * 5) & kInputGenMask;

      uint64_t prod = RefMulDiv(ow.first, ow.second, a, b);
      uint64_t mac_sum = mac_addw
                         ? static_cast<uint64_t>(static_cast<int64_t>(
                               static_cast<int32_t>(static_cast<uint32_t>(prod) + static_cast<uint32_t>(c))))
                         : (prod + c);
      uint64_t exp1 = (mac && !dst2) ? mac_sum : prod;
      uint64_t exp2 = mac_sum;

      h.dut->req_valid        = 1;
      h.dut->req_op           = ow.first;
      h.dut->req_w            = ow.second ? 1 : 0;
      h.dut->req_a            = a;
      h.dut->req_b            = b;
      h.dut->req_rob_index    = rob;
      h.dut->req_rob_gen      = rgen;
      h.dut->req_uop_index    = uop;
      h.dut->req_dst_tag      = tag1;
      h.dut->req_dst_gen      = gen1;
      h.dut->req_mac_valid_i  = mac ? 1 : 0;
      h.dut->req_mac_addw_i   = mac_addw ? 1 : 0;
      h.dut->req_mac_dst2_v_i = dst2 ? 1 : 0;
      h.dut->req_mac_c_i      = c;
      h.dut->req_dst2_tag_i   = tag2;
      h.dut->req_dst2_gen_i   = gen2;
      h.dut->eval();

      Check(h.dut->req_ready == 1, "md_unit II=1 req_ready dropped during MUL/MAC stream");
      q.push_back({exp1, exp2, dst2, rob, rgen, uop, tag1, gen1, tag2, gen2, h.cyc});
      ++issued;
    } else {
      h.dut->req_valid = 0;
      h.dut->eval();
    }

    if (h.dut->wb_valid) {
      Check(!q.empty(), "Spurious md_unit wb_valid");
      if (!q.empty()) {
        ExpWb e = q.front();
        q.pop_front();
        Check((h.cyc - e.issue_cyc) == 3, "md_unit MUL/MAC latency != 3");
        WbFields f1 = DecodeWb(h.dut->wb_ev);
        Check(f1.value == e.val1, "md_unit wb_ev.value mismatch");
        Check(f1.value_valid, "md_unit wb_ev.value_valid low");
        Check(f1.rob_idx == e.rob && f1.rob_gen == e.rgen && f1.uop_idx == e.uop,
              "md_unit wb_ev id mismatch");
        Check(f1.dst_tag == e.tag1 && f1.dst_gen == e.gen1, "md_unit wb_ev dst mismatch");
        Check((h.dut->wb2_valid_o != 0) == e.has_wb2, "md_unit wb2_valid_o mismatch");
        if (e.has_wb2) {
          WbFields f2 = DecodeWb(h.dut->wb2_ev_o);
          Check(f2.value == e.val2, "md_unit wb2_ev_o.value mismatch");
          Check(f2.dst_tag == e.tag2 && f2.dst_gen == e.gen2, "md_unit wb2 dst mismatch");
        }
        ++completed;
      }
    }
    h.Step();
  }
  std::printf("PASS [md_unit.ii1_mul_mac]: %d back-to-back II=1 MUL + 1/2-dest MAC exact\n", kTotal);

  // ---- Test 2: 2,000 Selective pflush Younger-ROB Cancellation Tests ----
  // Fill M3 (oldest, head+0), M2 (head+1), M1 (head+2) across ROB wraparound,
  // assert pflush with keep in {0, 1, 2, 3}, and prove ONLY kept entries WB!
  h.Reset();
  for (int t = 0; t < 2000; ++t) {
    uint8_t head = rng.Next() & kRobMask;
    uint8_t keep = static_cast<uint8_t>(t % 4);  // 0, 1, 2, 3
    uint64_t exp_val[3];
    uint8_t  robs[3];
    for (int k = 0; k < 3; ++k) {
      robs[k] = (head + k) & kRobMask;
      uint64_t a = rng.NextInteresting(), b = rng.NextInteresting();
      exp_val[k] = RefMulDiv(MD_MUL, false, a, b);
      h.dut->req_valid       = 1;
      h.dut->req_op          = MD_MUL;
      h.dut->req_w           = 0;
      h.dut->req_a           = a;
      h.dut->req_b           = b;
      h.dut->req_rob_index   = robs[k];
      h.dut->req_rob_gen     = static_cast<uint8_t>(k + 1);
      h.dut->req_uop_index   = 0;
      h.dut->req_dst_tag     = static_cast<uint8_t>(k + 1);
      h.dut->req_dst_gen     = 1;
      h.dut->req_mac_valid_i = 0;
      h.dut->pflush_valid_i  = 0;
      h.dut->wb_ready        = 1;
      h.dut->eval();
      Check(h.dut->req_ready == 1, "pflush setup req_ready low");
      h.Step();
    }
    // Now op0 is in M3, op1 is in M2, op2 is in M1!
    // Fire pflush on this exact cycle (keeping dist < keep: i.e. op[0..keep-1])
    h.dut->req_valid      = 0;
    h.dut->pflush_valid_i = 1;
    h.dut->pflush_head_i  = head;
    h.dut->pflush_keep_i  = keep;

    std::vector<uint64_t> got_vals;
    std::vector<uint8_t>  got_robs;
    for (int d = 0; d < 6; ++d) {
      if (d > 0) h.dut->pflush_valid_i = 0;
      h.dut->eval();
      if (h.dut->wb_valid) {
        WbFields f = DecodeWb(h.dut->wb_ev);
        got_vals.push_back(f.value);
        got_robs.push_back(f.rob_idx);
      }
      h.Step();
    }
    Check(got_vals.size() == keep,
          "pflush kept wrong count: expected " + std::to_string(keep) +
          ", got " + std::to_string(got_vals.size()));
    for (int k = 0; k < keep && k < static_cast<int>(got_vals.size()); ++k) {
      Check(got_vals[k] == exp_val[k] && got_robs[k] == robs[k],
            "pflush surviving op data/rob mismatch at slot " + std::to_string(k));
    }
    Check(h.dut->o_busy == 0, "md_unit o_busy still high after pflush drain");
  }
  std::printf("PASS [md_unit.pflush_3stage]: 2,000 selective M1/M2/M3 younger-ROB pflush tests exact\n");
  return g_errors ? 1 : 0;
}

#elif defined(TB_W26_PRED_MODE)
// ============================================================================
// MODE 3: mosaic_predictor — BTB=512/1024 2-way + RAS=32 + TAGE/LP/ITTAGE
//         Verified under BOTH SYNC_PRED_SRAM=0 and SYNC_PRED_SRAM=1!
// ============================================================================
#ifndef TB_BTB_ENTRIES
#define TB_BTB_ENTRIES 512
#endif
#ifndef TB_RAS_ENTRIES
#define TB_RAS_ENTRIES 32
#endif
#ifndef TB_SYNC_PRED_SRAM
#define TB_SYNC_PRED_SRAM 1
#endif
#ifndef TB_ENABLE_TAGE
#define TB_ENABLE_TAGE 1
#endif

struct PredHarness {
  std::unique_ptr<Vmosaic_predictor> dut;
  static constexpr uint32_t kBtbSets = TB_BTB_ENTRIES;
  static constexpr uint32_t kRasDepth = TB_RAS_ENTRIES;
  static constexpr bool     kSync = (TB_SYNC_PRED_SRAM != 0);
  static constexpr bool     kTage = (TB_ENABLE_TAGE != 0);

  PredHarness() : dut(std::make_unique<Vmosaic_predictor>()) {}

  void IdleInputs() {
    dut->q_pc            = 0;
    dut->q_valid         = 0;
    dut->q_is_branch     = 0;
    dut->q_is_jump       = 0;
    dut->q_is_return     = 0;
    dut->q_is_indir_i    = 0;
    dut->upd_valid       = 0;
    dut->upd_pc          = 0;
    dut->upd_is_branch   = 0;
    dut->upd_is_jump     = 0;
    dut->upd_is_call     = 0;
    dut->upd_is_return   = 0;
    dut->upd_taken       = 0;
    dut->upd_target      = 0;
    dut->upd_has_link    = 0;
    dut->upd_link_pc     = 0;
    dut->ckpt_valid      = 0;
    dut->flush           = 0;
    dut->spec_br_valid_i = 0;
    dut->spec_br_taken_i = 0;
    dut->ghr_recover_i   = 0;
    dut->upd_ghr_i       = 0;
    dut->upd_mispred_i   = 0;
    dut->upd_ghr32_i     = 0;
    dut->use_ghr32_i     = 0;
    dut->upd_is_indir_i  = 0;
    dut->upd_ghr64_i     = 0;
    dut->use_ghr64_i     = 0;
    dut->upd_phr16_i     = 0;
    dut->q2_valid_i      = 0;
    dut->q2_pc_i         = 0;
    dut->q2_br1_taken_i  = 0;
    dut->spec_br2_valid_i = 0;
    dut->spec_br2_taken_i = 0;
    dut->upd_ghr_hi_i    = 0;
    dut->upd_skip_lp_i   = 0;
    dut->upd_lp_only_i   = 0;
  }

  void Step() {
    dut->eval();
    dut->clk = 1;
    dut->eval();
    dut->clk = 0;
    dut->eval();
  }

  void Reset() {
    dut->clk = 0;
    dut->rst = 1;
    IdleInputs();
    for (int i = 0; i < 3; ++i) Step();
    dut->rst = 0;
    dut->eval();
    // Allow cold-reset 1RW SRAM scrubbers (BPU/BTB/TAGE/SC/ITT/LP) to finish
    if (kSync) {
      const uint32_t scrub_cycs = (kBtbSets > 1024 ? kBtbSets : 1024) + 32;
      for (uint32_t i = 0; i < scrub_cycs; ++i) Step();
    } else if (kTage) {
      // Async packed BPU scrubber still runs 128 cycles
      for (int i = 0; i < 160; ++i) Step();
    }
  }

  void UpdateBtb(uint64_t pc, uint64_t tgt, bool is_br, bool taken = true) {
    IdleInputs();
    dut->upd_valid     = 1;
    dut->upd_pc        = pc;
    dut->upd_is_branch = is_br ? 1 : 0;
    dut->upd_is_jump   = is_br ? 0 : 1;
    dut->upd_taken     = taken ? 1 : 0;
    dut->upd_target    = tgt;
    Step();
    IdleInputs();
    // Under SYNC_PRED_SRAM=1, 2-way BTB update is a 2-phase 1RW RMW (read -> write)
    if (kSync) {
      Step();
      Step();
    }
  }

  struct QRes {
    bool     btb_hit;
    bool     taken;
    bool     redirect;
    uint64_t target;
    bool     ras_valid;
    bool     ras_uf;
  };

  QRes Query(uint64_t pc, bool is_br, bool is_jmp, bool is_ret = false, bool is_indir = false) {
    IdleInputs();
    dut->q_valid      = 1;
    dut->q_pc         = pc;
    dut->q_is_branch  = is_br ? 1 : 0;
    dut->q_is_jump    = is_jmp ? 1 : 0;
    dut->q_is_return  = is_ret ? 1 : 0;
    dut->q_is_indir_i = is_indir ? 1 : 0;
    if (kSync) {
      Step();  // F0 launch -> F1 registered SRAM output ready
    } else {
      dut->eval();
    }
    QRes r{};
    r.btb_hit   = dut->pred_btb_hit != 0;
    r.taken     = dut->pred_taken != 0;
    r.redirect  = dut->pred_redirect != 0;
    r.target    = dut->pred_target;
    r.ras_valid = dut->pred_ras_valid != 0;
    r.ras_uf    = dut->pred_ras_underflow != 0;
    IdleInputs();
    return r;
  }
};

int RunPredictorTests() {
  PredHarness h;
  Rng64 rng;

  if (PredHarness::kSync && PredHarness::kBtbSets >= 512) {
    constexpr unsigned count = 16;
    constexpr uint64_t base = 0x80008000, target = 0x80033000;
    for (unsigned gap : {0U, 2U}) {
      h.Reset();
      for (unsigned i = 0; i < count; ++i) {
        h.IdleInputs();
        h.dut->upd_valid = 1;
        h.dut->upd_pc = base + 4 * i;
        h.dut->upd_is_jump = h.dut->upd_taken = 1;
        h.dut->upd_target = target + 8 * i;
        h.Step();
        h.IdleInputs();
        for (unsigned idle = 0; idle < gap; ++idle) h.Step();
      }
      for (unsigned idle = 0; idle < count; ++idle) h.Step();
      unsigned hits = 0;
      for (unsigned i = 0; i < count; ++i) {
        const auto prediction = h.Query(base + 4 * i, false, true);
        Check(!prediction.btb_hit || prediction.target == target + 8 * i,
              "BTB burst returned a different branch's target");
        if (prediction.btb_hit) ++hits;
      }
      if (gap) Check(hits == count, "BTB missed an update with two idle cycles");
      std::printf("BTB training entries=%u gap=%u correct=%u/%u\n",
                  PredHarness::kBtbSets, gap, hits, count);
    }
  }

  // ---- Test 1: Full 512/1024-Set 2-Way Set-Associative BTB + PLRU + Kind ----
  h.Reset();
  const uint64_t stride = static_cast<uint64_t>(PredHarness::kBtbSets) * 2ULL;

  // 1a. Verify cold-reset BTB is 100% empty across all sets
  for (uint32_t s = 0; s < PredHarness::kBtbSets; ++s) {
    uint64_t pc = 0x80000000ULL + (static_cast<uint64_t>(s) << 1);
    auto r = h.Query(pc, false, true);
    Check(!r.btb_hit, "Post-reset BTB false hit at set " + std::to_string(s));
  }

  // 1b. Populate ALL BTB sets with 2 colliding PCs (Way 0 + Way 1) and verify
  //     BOTH hit with exact target (proves true 2-way, 0 duplicate eviction!)
  std::vector<uint64_t> tgt0(PredHarness::kBtbSets), tgt1(PredHarness::kBtbSets);
  for (uint32_t s = 0; s < PredHarness::kBtbSets; ++s) {
    uint64_t pc0 = 0x80000000ULL + (static_cast<uint64_t>(s) << 1);
    uint64_t pc1 = pc0 + stride;
    tgt0[s] = 0x90000000ULL + (static_cast<uint64_t>(s) << 4);
    tgt1[s] = 0xA0000000ULL + (static_cast<uint64_t>(s) << 4);
    h.UpdateBtb(pc0, tgt0[s], false);  // JUMP in Way 0
    if (PredHarness::kTage) {
      h.UpdateBtb(pc1, tgt1[s], true); // BRANCH in Way 1 (tests kind too!)
    }
  }
  uint32_t w0_hits = 0, w1_hits = 0;
  for (uint32_t s = 0; s < PredHarness::kBtbSets; ++s) {
    uint64_t pc0 = 0x80000000ULL + (static_cast<uint64_t>(s) << 1);
    uint64_t pc1 = pc0 + stride;
    uint64_t pc_alias = pc0 + 2 * stride;
    auto r0 = h.Query(pc0, false, true);
    Check(r0.btb_hit && r0.target == tgt0[s],
          "BTB Way 0 miss/target mismatch at set " + std::to_string(s));
    if (r0.btb_hit && r0.target == tgt0[s]) ++w0_hits;

    // Kind isolation: pc0 was trained as JUMP, querying as BRANCH must MISS!
    auto r0_wrong_kind = h.Query(pc0, true, false);
    Check(!r0_wrong_kind.btb_hit, "BTB kind isolation broken at set " + std::to_string(s));

    // Tag isolation: 3rd colliding PC must MISS!
    auto r_alias = h.Query(pc_alias, false, true);
    Check(!r_alias.btb_hit, "BTB tag aliasing false hit at set " + std::to_string(s));

    if (PredHarness::kTage) {
      auto r1 = h.Query(pc1, true, false);
      Check(r1.btb_hit && r1.target == tgt1[s],
            "BTB Way 1 miss/target mismatch at set " + std::to_string(s));
      if (r1.btb_hit && r1.target == tgt1[s]) ++w1_hits;
    }
  }
  Check(w0_hits == PredHarness::kBtbSets, "BTB Way 0 hit count mismatch");
  if (PredHarness::kTage) {
    Check(w1_hits == PredHarness::kBtbSets, "BTB Way 1 hit count mismatch");
  }

  // 1c. PLRU replacement + tag update in-place verification (no duplicate entry!)
  if (PredHarness::kTage) {
    for (uint32_t s = 0; s < 64; ++s) {
      uint64_t pc0 = 0x80000000ULL + (static_cast<uint64_t>(s) << 1);
      uint64_t pc1 = pc0 + stride;
      uint64_t pc2 = pc0 + 2 * stride;
      uint64_t new_tgt0 = 0xB0000000ULL + (static_cast<uint64_t>(s) << 4);
      uint64_t tgt2     = 0xC0000000ULL + (static_cast<uint64_t>(s) << 4);
      // Re-update pc0 in-place (updates target & sets PLRU=1 -> Way 1 is LRU!)
      h.UpdateBtb(pc0, new_tgt0, false);
      // Both pc0 (with new_tgt0) and pc1 must STILL hit (no duplicate eviction!)
      auto r0 = h.Query(pc0, false, true);
      auto r1 = h.Query(pc1, true, false);
      Check(r0.btb_hit && r0.target == new_tgt0, "BTB in-place Way 0 update failed");
      Check(r1.btb_hit && r1.target == tgt1[s], "BTB in-place update clobbered Way 1!");
      // Now insert pc2 -> PLRU must evict Way 1 (pc1) and KEEP Way 0 (pc0)!
      h.UpdateBtb(pc2, tgt2, false);
      auto r0_after = h.Query(pc0, false, true);
      auto r1_after = h.Query(pc1, true, false);
      auto r2_after = h.Query(pc2, false, true);
      Check(r0_after.btb_hit && r0_after.target == new_tgt0, "PLRU evicted MRU Way 0!");
      Check(!r1_after.btb_hit, "PLRU failed to evict LRU Way 1!");
      Check(r2_after.btb_hit && r2_after.target == tgt2, "PLRU failed to insert Way 1!");
    }
  }
  std::printf("PASS [pred.btb_%u_sync%d]: Way0=%u/%u Way1=%u/%u + PLRU + tag/kind exact\n",
              PredHarness::kBtbSets, PredHarness::kSync ? 1 : 0,
              w0_hits, PredHarness::kBtbSets, w1_hits, PredHarness::kTage ? PredHarness::kBtbSets : 0);

  // ---- Test 2: RAS=32 Deep Call/Return + Overflow + Underflow + Checkpoint/Flush ----
  h.Reset();
  // 2a. Empty RAS underflow
  auto r_empty = h.Query(0x80001000ULL, false, true, true);
  Check(!r_empty.ras_valid && r_empty.ras_uf, "Empty RAS did not signal underflow");

  // 2b. Push full RAS_ENTRIES (32) nested calls
  for (uint32_t i = 0; i < PredHarness::kRasDepth; ++i) {
    h.IdleInputs();
    h.dut->upd_valid    = 1;
    h.dut->upd_pc       = 0x80002000ULL + i * 4;
    h.dut->upd_is_jump  = 1;
    h.dut->upd_is_call  = 1;
    h.dut->upd_taken    = 1;
    h.dut->upd_has_link = 1;
    h.dut->upd_link_pc  = 0x70000000ULL + (i + 1) * 4;
    h.dut->eval();
    Check(!h.dut->ras_overflow, "Premature RAS overflow at depth " + std::to_string(i));
    h.Step();
    if (PredHarness::kSync) { h.IdleInputs(); h.Step(); }
  }
  // 2c. 33rd push MUST trigger ras_overflow!
  h.IdleInputs();
  h.dut->upd_valid    = 1;
  h.dut->upd_pc       = 0x80002F00ULL;
  h.dut->upd_is_jump  = 1;
  h.dut->upd_is_call  = 1;
  h.dut->upd_taken    = 1;
  h.dut->upd_has_link = 1;
  h.dut->upd_link_pc  = 0x7000FFFFULL;
  h.dut->eval();
  Check(h.dut->ras_overflow == 1, "RAS overflow not signalled on depth+1 push");
  h.Step();
  if (PredHarness::kSync) { h.IdleInputs(); h.Step(); }

  // 2d. Saturating RAS drops overflowing push; verify all 32 stored entries pop in LIFO order!
  for (int i = static_cast<int>(PredHarness::kRasDepth) - 1; i >= 0; --i) {
    uint64_t exp_ret = 0x70000000ULL + static_cast<uint64_t>(i + 1) * 4;
    auto rq = h.Query(0x80003000ULL, false, true, true);
    Check(rq.ras_valid && rq.target == exp_ret,
          "RAS LIFO pop mismatch at level " + std::to_string(i));
    // Commit the return pop
    h.IdleInputs();
    h.dut->upd_valid     = 1;
    h.dut->upd_pc        = 0x80003000ULL;
    h.dut->upd_is_jump   = 1;
    h.dut->upd_is_return = 1;
    h.dut->upd_taken     = 1;
    h.dut->eval();
    Check(!h.dut->ras_underflow, "Unexpected RAS underflow at level " + std::to_string(i));
    h.Step();
    if (PredHarness::kSync) { h.IdleInputs(); h.Step(); }
  }
  auto r_after = h.Query(0x80003000ULL, false, true, true);
  Check(!r_after.ras_valid && r_after.ras_uf, "RAS not empty after popping all 32 entries");

  // 2e. Checkpoint + speculative pops + flush recovery
  h.IdleInputs();
  h.dut->upd_valid = 1; h.dut->upd_is_jump = 1; h.dut->upd_is_call = 1; h.dut->upd_taken = 1;
  h.dut->upd_has_link = 1; h.dut->upd_link_pc = 0x55550004ULL;
  h.Step();
  if (PredHarness::kSync) { h.IdleInputs(); h.Step(); }
  // Save checkpoint with 0x55550004 on top (depth=1), while popping speculatively
  h.IdleInputs();
  h.dut->ckpt_valid = 1;
  h.dut->upd_valid = 1; h.dut->upd_is_jump = 1; h.dut->upd_is_return = 1; h.dut->upd_taken = 1;
  h.Step();
  // Flush restores pre-edge checkpoint (depth=1, top=0x55550004)!
  h.IdleInputs();
  h.dut->flush = 1;
  h.Step();
  auto r_rec = h.Query(0x80003000ULL, false, true, true);
  Check(r_rec.ras_valid && r_rec.target == 0x55550004ULL, "RAS checkpoint/flush recovery failed");
  std::printf("PASS [pred.ras_%u_sync%d]: 32-deep LIFO + overflow + underflow + ckpt/flush exact\n",
              PredHarness::kRasDepth, PredHarness::kSync ? 1 : 0);

  // ---- Test 3: Loop Predictor >1024-Iteration Saturation & ITTAGE Polymorphic ----
  if (PredHarness::kTage) {
    h.Reset();
    // 3a. Train a 1,100-iteration loop (>1023 counter max): loop predictor MUST
    //     saturate cleanly and NEVER wrap at 1024 to mispredict exit!
    const uint64_t lp_pc = 0x80004040ULL;
    const uint64_t lp_tgt = 0x80004000ULL;
    for (int it = 0; it < 1100; ++it) {
      h.IdleInputs();
      h.dut->upd_valid     = 1;
      h.dut->upd_pc        = lp_pc;
      h.dut->upd_is_branch = 1;
      h.dut->upd_taken     = 1;
      h.dut->upd_target    = lp_tgt;
      h.Step();
      if (PredHarness::kSync) { h.IdleInputs(); h.Step(); }
    }
    auto r_lp = h.Query(lp_pc, true, false);
    Check(r_lp.taken, "Loop predictor falsely predicted NOT-TAKEN after >1024 taken iters (wrap bug!)");

    // 3b. ITTAGE polymorphic indirect branch: 2 distinct targets under 2 distinct GHRs
    const uint64_t ind_pc = 0x80005080ULL;
    const uint64_t ind_t0 = 0x80006000ULL;
    const uint64_t ind_t1 = 0x80007000ULL;
    const uint64_t ghr0   = 0x0000000012345678ULL;
    const uint64_t ghr1   = 0x00000000FEDCBA98ULL;
    for (int r = 0; r < 6; ++r) {
      // Train (ghr0 -> ind_t0) and (ghr1 -> ind_t1)
      h.IdleInputs();
      h.dut->upd_valid = 1; h.dut->upd_pc = ind_pc; h.dut->upd_is_jump = 1;
      h.dut->upd_is_indir_i = 1; h.dut->upd_taken = 1; h.dut->upd_target = ind_t0;
      h.dut->upd_mispred_i = (r == 0) ? 1 : 0;
      h.dut->use_ghr64_i = 1; h.dut->upd_ghr64_i = ghr0;
      h.Step();
      if (PredHarness::kSync) { h.IdleInputs(); h.Step(); h.Step(); }

      h.IdleInputs();
      h.dut->upd_valid = 1; h.dut->upd_pc = ind_pc; h.dut->upd_is_jump = 1;
      h.dut->upd_is_indir_i = 1; h.dut->upd_taken = 1; h.dut->upd_target = ind_t1;
      h.dut->upd_mispred_i = (r == 0) ? 1 : 0;
      h.dut->use_ghr64_i = 1; h.dut->upd_ghr64_i = ghr1;
      h.Step();
      if (PredHarness::kSync) { h.IdleInputs(); h.Step(); h.Step(); }
    }
    // Recover spec GHR to ghr0 and query ind_pc -> expect ind_t0
    h.IdleInputs();
    h.dut->ghr_recover_i = 1; h.dut->use_ghr64_i = 1; h.dut->upd_ghr64_i = ghr0;
    h.Step();
    auto ri0 = h.Query(ind_pc, false, true, false, true);
    // Recover spec GHR to ghr1 and query ind_pc -> expect ind_t1
    h.IdleInputs();
    h.dut->ghr_recover_i = 1; h.dut->use_ghr64_i = 1; h.dut->upd_ghr64_i = ghr1;
    h.Step();
    auto ri1 = h.Query(ind_pc, false, true, false, true);
    Check(ri0.target == ind_t0 && ri1.target == ind_t1,
          "ITTAGE polymorphic targets failed: got " + std::to_string(ri0.target) +
          " & " + std::to_string(ri1.target));
    std::printf("PASS [pred.lp_ittage_sync%d]: >1024-iter LP saturation + ITTAGE polymorphic targets exact\n",
                PredHarness::kSync ? 1 : 0);
  }
  return g_errors ? 1 : 0;
}
#endif

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  int rc = 0;
#if defined(TB_W26_MULDIV_MODE)
  rc = RunMulDivTests();
#elif defined(TB_W26_MD_UNIT_MODE)
  rc = RunMdUnitTests();
#elif defined(TB_W26_PRED_MODE)
  rc = RunPredictorTests();
#endif
  std::printf("SUMMARY: checks=%llu errors=%llu -> %s\n",
              static_cast<unsigned long long>(g_checks),
              static_cast<unsigned long long>(g_errors),
              (rc == 0 && g_errors == 0) ? "PASS" : "FAIL");
  return (rc == 0 && g_errors == 0) ? 0 : 1;
}
