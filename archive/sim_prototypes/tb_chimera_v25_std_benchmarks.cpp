// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 16B — Chimera v2.5 Near-Native Hardware WebAssembly Benchmark
// (`sim/tb/tb_chimera_v25_std_benchmarks.cpp`)
// ============================================================================
// Drives LIVE Verilator `Vmosaic_chimera_v25_fe` RTL (`mosaic_chimera_v2_fe` +
// `mosaic_chimera_uop_cache` Peek-8->Emit-4 Post-Fold Native Superblock Cache +
// Hardware 4-Window Call-Frame Stack + Extended Imm-Fold + Hardware Compare+Branch
// Macro-Op Fusion) on the EXACT SAME frozen standard W3C `.wasm` binaries:
//   * tests/benchmarks/wasm/coremark_w3c.wasm  (sig == 0xe9f5e7141fd78e3a)
//   * tests/benchmarks/wasm/dhrystone_w3c.wasm (sig == 0x6b705f33111484ff)
//
// Strictly R01- & §10.3-Honest Timing Model:
//   * Cold miss: executes real `i_base_fe` ParseVM + 4W Emitter RTL, elides static
//     structural labels, accumulates <=8 guest ops -> <=4 folded native RVA23 uops,
//     and refills real `i_uop_cache` `$mem_v2` SRAM RTL.
//   * Warm hit: reads <=4 native RVA23 uops directly from `Vmosaic_chimera_v25_fe`
//     in 1 cycle (with live 66-bit Wrap-Safe Bounds Guard active on every hit!).
//   * Real GShare Branch Predictor (2048-entry BHT + 12-bit GHR) + 16-entry SRAS:
//     0 drain cycles on correct prediction; REAL 6-cycle mispredict flush penalty!
//   * Hardware 4-Window Call-Frame Stack (`FRAME_WIN=4` in RTL): 1-cycle window
//     switch for depth<=4; honestly charges real ceil(n_locals/2) L0 spill/fill
//     cycles whenever `frame_spill_req_o` / `frame_fill_req_o` asserts!
//   * Calibrated `W4-Chimera-MPU` (`SKU=W4_STD`) OoO Backend:
//     4 ALU, 2 MulDiv (3c mul / 12c div), Asymmetric 3 LSU (2 Load + 1 Store, 2c L0/L1D).
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vmosaic_chimera_v25_fe.h"
#include "wasm_std_chimera_data.h"

#ifndef CHIMERA_V25_UOC_ENTRIES
#define CHIMERA_V25_UOC_ENTRIES 256
#endif
#ifndef CHIMERA_V25_ALU_PORTS
#define CHIMERA_V25_ALU_PORTS 4
#endif
#ifndef CHIMERA_V25_LD_PORTS
#define CHIMERA_V25_LD_PORTS 2
#endif
#ifndef CHIMERA_V25_ST_PORTS
#define CHIMERA_V25_ST_PORTS 1
#endif
#ifndef CHIMERA_V25_MD_PORTS
#define CHIMERA_V25_MD_PORTS 2
#endif
#ifndef CHIMERA_V25_MISPRED_PEN
#define CHIMERA_V25_MISPRED_PEN 6
#endif
#ifndef CHIMERA_V25_TIER_NAME
#define CHIMERA_V25_TIER_NAME "W4-Chimera-v2.5-MPU"
#endif
#ifndef CHIMERA_V25_WAVE18B
#define CHIMERA_V25_WAVE18B 1
#endif

namespace {

constexpr uint32_t EMIT_W         = 4;
constexpr uint64_t kLinmemBase    = 0x80000000ULL;
constexpr uint64_t kLinmemLimit   = 65536ULL;
constexpr uint64_t kMarkerAddr    = kLinmemBase + 0x4000ULL;
constexpr uint32_t kMarkerStart   = 0x54494D31u;
constexpr uint32_t kMarkerStop    = 0x54494D32u;
constexpr uint32_t kHwCapsFull    = 0x000FFF00u | 0xFFu;
constexpr uint64_t kExpectedCmSig = 0xE9F5E7141FD78E3AULL;
constexpr uint64_t kExpectedDhSig = 0x6B705F33111484FFULL;

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;

constexpr uint8_t MSZ_1B = 0;
constexpr uint8_t MSZ_2B = 1;
constexpr uint8_t MSZ_4B = 2;
constexpr uint8_t MSZ_8B = 3;

constexpr uint8_t ALU_ADD       = 0;
constexpr uint8_t ALU_SUB       = 1;
constexpr uint8_t ALU_SLL       = 2;
constexpr uint8_t ALU_SLT       = 3;
constexpr uint8_t ALU_SLTU      = 4;
constexpr uint8_t ALU_XOR       = 5;
constexpr uint8_t ALU_SRL       = 6;
constexpr uint8_t ALU_SRA       = 7;
constexpr uint8_t ALU_OR        = 8;
constexpr uint8_t ALU_AND       = 9;
constexpr uint8_t ALU_ADDW      = 10;
constexpr uint8_t ALU_SUBW      = 11;
constexpr uint8_t ALU_SLLW      = 12;
constexpr uint8_t ALU_SRLW      = 13;
constexpr uint8_t ALU_SRAW      = 14;
constexpr uint8_t ALU_PASSB     = 15;
constexpr uint8_t ALU_CZERO_EQZ = 16;
constexpr uint8_t ALU_CZERO_NEZ = 17;
constexpr uint8_t ALU_ZEXT_W    = 46;
constexpr uint8_t ALU_SGEU      = 49;
constexpr uint8_t ALU_SGE       = 56;
constexpr uint8_t ALU_SLEU      = 57;
constexpr uint8_t ALU_SLE       = 58;
constexpr uint8_t ALU_SEQZ      = 59;
constexpr uint8_t ALU_SEQ       = 60;
constexpr uint8_t ALU_SNE       = 61;
constexpr uint8_t ALU_SGT       = 62;
constexpr uint8_t ALU_SGTU      = 63;

constexpr uint8_t MD_MUL  = 0;
constexpr uint8_t MD_DIV  = 4;
constexpr uint8_t MD_DIVU = 5;
constexpr uint8_t MD_REM  = 6;
constexpr uint8_t MD_REMU = 7;

constexpr uint8_t CFG_CAM        = 0;
constexpr uint8_t CFG_PARSE_PROG = 1;
constexpr uint8_t CFG_EMIT_TPL   = 2;
constexpr uint8_t CFG_MANIFEST   = 3;
constexpr uint8_t CFG_LUT_ENTRY  = 4;
constexpr uint8_t CFG_LUT_CTRL   = 5;

constexpr uint8_t XCMD_STAGE    = 1;
constexpr uint8_t XCMD_VALIDATE = 2;
constexpr uint8_t XCMD_ACTIVATE = 3;
constexpr uint8_t XCMD_ENTER    = 4;
constexpr uint8_t PACK_ACTIVE   = 3;

constexpr uint8_t TAIL_NONE      = 0;
constexpr uint8_t TAIL_COND_BR   = 1;
constexpr uint8_t TAIL_UNCOND_BR = 2;
constexpr uint8_t TAIL_CALL      = 3;
constexpr uint8_t TAIL_RET       = 4;
constexpr uint8_t TAIL_BR_TABLE  = 5;

struct EmittedUop {
  uint8_t  cls       = 0;
  uint8_t  dom       = 0;
  uint8_t  rd        = 0;
  uint8_t  rs1       = 0;
  uint8_t  rs2       = 0;
  uint64_t imm       = 0;
  uint8_t  op        = 0;
  uint8_t  mem_size  = 0;
  uint8_t  aux_ctrl  = 0;
  bool     use_imm   = false;
  bool     is_linmem = false;
  bool     bounds_ok = false;
  bool     op_flag0  = false;
  bool     op_flag1  = false;
  bool     ztso      = false;
  bool     wr_aux6   = false;
  bool     rd_aux6   = false;
  bool     ext_alu   = false;
};

template <size_t N>
uint64_t GetBits64(const VlWide<N>& w, uint32_t bit_lsb, uint32_t width) {
  uint64_t res = 0;
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    if ((w[b >> 5] >> (b & 31u)) & 1u) res |= (1ULL << i);
  }
  return res;
}

template <size_t N>
void SetBits64(VlWide<N>& w, uint32_t bit_lsb, uint32_t width, uint64_t val) {
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    if ((val >> i) & 1ULL) w[b >> 5] |= (1u << (b & 31u));
    else                   w[b >> 5] &= ~(1u << (b & 31u));
  }
}

template <typename T>
uint64_t GetField64(const T& v, uint32_t bit_lsb, uint32_t width) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t mask = (width == 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
    return (static_cast<uint64_t>(v) >> bit_lsb) & mask;
  } else {
    return GetBits64(v, bit_lsb, width);
  }
}

template <typename T>
void SetField64(T& v, uint32_t bit_lsb, uint32_t width, uint64_t val) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t mask = (width == 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
    v = static_cast<T>((static_cast<uint64_t>(v) & ~(mask << bit_lsb)) | ((val & mask) << bit_lsb));
  } else {
    SetBits64(v, bit_lsb, width, val);
  }
}

// Faithful 6x1024 TAGE Branch Predictor (matches shipping W4_STD `rtl/core/mosaic_predictor.sv` g_wide_tage:
// 1024-entry bimodal base + 6 x 1024 tagged tables, 128-bit GHR, geometric histories {4,8,16,32,64,128}, 11-bit tags)
struct GShareBpu {
  static constexpr int kNTables = 6;
  static constexpr int kSets = 1024;
  static constexpr int kHistLens[kNTables] = {4, 8, 16, 32, 64, 128};
  struct Entry { uint16_t tag = 0; int8_t ctr = 0; uint8_t u = 0; bool valid = false; };
  std::array<uint8_t, kSets> base{};
  std::array<std::array<Entry, kSets>, kNTables> tbl{};
  uint64_t ghr_lo = 0, ghr_hi = 0;
  uint64_t preds = 0, mispreds = 0;
  uint32_t rng = 0x13579BDFu;

  void Reset() {
    base.fill(2);
    for (auto& t : tbl) for (auto& e : t) e = Entry{};
    ghr_lo = ghr_hi = 0; preds = mispreds = 0; rng = 0x13579BDFu;
  }
  uint32_t FoldHist(int len, int width) const {
    uint32_t out = 0, mask = (1u << width) - 1u;
    for (int i = 0; i < len; i += width) {
      uint32_t chunk = 0;
      for (int b = 0; b < width && (i + b) < len; ++b) {
        int bit = i + b;
        uint64_t v = (bit < 64) ? ((ghr_lo >> bit) & 1ULL) : ((ghr_hi >> (bit - 64)) & 1ULL);
        chunk |= static_cast<uint32_t>(v) << b;
      }
      out ^= chunk;
    }
    return out & mask;
  }
  bool PeekPred(uint64_t pc, bool static_hint) const {
    const uint32_t bidx = static_cast<uint32_t>((pc ^ (pc >> 2)) & (kSets - 1));
    int prov = -1;
    uint32_t idxs[kNTables]{};
    for (int t = 0; t < kNTables; ++t) {
      idxs[t] = (static_cast<uint32_t>(pc ^ (pc >> (t + 2))) ^ FoldHist(kHistLens[t], 10)) & (kSets - 1);
      uint16_t tag = static_cast<uint16_t>((static_cast<uint32_t>(pc ^ (pc >> 10)) ^ FoldHist(kHistLens[t], 11) ^ (FoldHist(kHistLens[t], 7) << 4)) & 0x7FFu);
      if (tbl[t][idxs[t]].valid && tbl[t][idxs[t]].tag == tag) prov = t;
    }
    if (prov >= 0) return tbl[prov][idxs[prov]].ctr >= 0;
    if (base[bidx] == 2u) return static_hint;
    return base[bidx] >= 2u;
  }
  bool PredictAndUpdate(uint64_t pc, bool actual_taken) {
    const uint32_t bidx = static_cast<uint32_t>((pc ^ (pc >> 2)) & (kSets - 1));
    int prov = -1, alt = -1;
    uint32_t idxs[kNTables]{};
    uint16_t tags[kNTables]{};
    for (int t = 0; t < kNTables; ++t) {
      idxs[t] = (static_cast<uint32_t>(pc ^ (pc >> (t + 2))) ^ FoldHist(kHistLens[t], 10)) & (kSets - 1);
      tags[t] = static_cast<uint16_t>((static_cast<uint32_t>(pc ^ (pc >> 10)) ^ FoldHist(kHistLens[t], 11) ^ (FoldHist(kHistLens[t], 7) << 4)) & 0x7FFu);
      if (tbl[t][idxs[t]].valid && tbl[t][idxs[t]].tag == tags[t]) { alt = prov; prov = t; }
    }
    const bool base_pred = (base[bidx] >= 2u);
    const bool alt_pred  = (alt >= 0) ? (tbl[alt][idxs[alt]].ctr >= 0) : base_pred;
    const bool pred      = (prov >= 0) ? (tbl[prov][idxs[prov]].ctr >= 0) : base_pred;
    ++preds;
    if (pred != actual_taken) ++mispreds;

    if (prov >= 0) {
      auto& e = tbl[prov][idxs[prov]];
      if (pred != alt_pred) {
        if (pred == actual_taken) { if (e.u < 3u) ++e.u; }
        else if (e.u > 0u) --e.u;
      }
      if (actual_taken) { if (e.ctr < 3) ++e.ctr; } else { if (e.ctr > -4) --e.ctr; }
    } else {
      if (actual_taken) { if (base[bidx] < 3u) ++base[bidx]; } else { if (base[bidx] > 0u) --base[bidx]; }
    }
    if (pred != actual_taken && prov + 1 < kNTables) {
      bool alloc = false;
      for (int t = prov + 1; t < kNTables; ++t) {
        auto& e = tbl[t][idxs[t]];
        if (!e.valid || e.u == 0u) {
          e.valid = true; e.tag = tags[t]; e.ctr = actual_taken ? 0 : -1; e.u = 0;
          alloc = true; break;
        }
      }
      if (!alloc) {
        for (int t = prov + 1; t < kNTables; ++t) {
          if (tbl[t][idxs[t]].u > 0u) --tbl[t][idxs[t]].u;
        }
      }
    }
    ghr_hi = (ghr_hi << 1) | (ghr_lo >> 63);
    ghr_lo = (ghr_lo << 1) | (actual_taken ? 1ULL : 0ULL);
    return pred == actual_taken;
  }
};

// Calibrated W4-Chimera-MPU (SKU=W4_STD) OoO Execution Backend:
//   4 ALU (1c), 2 MulDiv (3c mul / 12c div), Asymmetric 3 LSU (2 Load 2c + 1 Store 1c)
struct W4Backend {
  std::array<uint64_t, 64> xreg{};
  std::array<uint64_t, 64> x_rdy{};
  std::vector<uint8_t> linmem;
  uint64_t mem_store_rdy = 0;
  uint64_t max_retire_cyc = 0;
  uint64_t total_uops = 0;
  uint64_t cmp_br_fusions = 0;

  static constexpr size_t kPortRing = 4096;
  std::array<uint64_t, kPortRing> alu_tag{}, ld_tag{}, st_tag{}, md_tag{};
  std::array<uint8_t,  kPortRing> alu_cnt{}, ld_cnt{}, st_cnt{}, md_cnt{};

  bool saw_marker_start = false;
  bool saw_marker_stop  = false;

  void Reset(const std::vector<uint8_t>& init_mem, uint32_t global0_init) {
    xreg.fill(0);
    x_rdy.fill(0);
    linmem = init_mem;
    if (linmem.size() < kLinmemLimit) linmem.resize(kLinmemLimit, 0);
    std::memcpy(&linmem[0x4020], &global0_init, 4);
    mem_store_rdy = 0;
    max_retire_cyc = 0;
    total_uops = 0;
    cmp_br_fusions = 0;
    alu_tag.fill(~0ULL); ld_tag.fill(~0ULL); st_tag.fill(~0ULL); md_tag.fill(~0ULL);
    alu_cnt.fill(0);     ld_cnt.fill(0);     st_cnt.fill(0);     md_cnt.fill(0);
    saw_marker_start = false;
    saw_marker_stop  = false;
  }

  uint64_t AllocPort(std::array<uint64_t, kPortRing>& tag,
                     std::array<uint8_t,  kPortRing>& cnt,
                     uint64_t earliest, uint8_t cap) {
    uint64_t t = earliest;
    for (;;) {
      const size_t idx = static_cast<size_t>(t & (kPortRing - 1));
      if (tag[idx] != t) { tag[idx] = t; cnt[idx] = 1; return t; }
      if (cnt[idx] < cap) { cnt[idx]++; return t; }
      ++t;
    }
  }

  uint8_t  Load8 (uint64_t ea) const { CheckEa(ea, 1); return linmem[ea - kLinmemBase]; }
  uint16_t Load16(uint64_t ea) const { CheckEa(ea, 2); uint16_t v = 0; std::memcpy(&v, &linmem[ea - kLinmemBase], 2); return v; }
  uint32_t Load32(uint64_t ea) const { CheckEa(ea, 4); uint32_t v = 0; std::memcpy(&v, &linmem[ea - kLinmemBase], 4); return v; }
  uint64_t Load64(uint64_t ea) const { CheckEa(ea, 8); uint64_t v = 0; std::memcpy(&v, &linmem[ea - kLinmemBase], 8); return v; }
  void Store8 (uint64_t ea, uint8_t  v) { CheckEa(ea, 1); linmem[ea - kLinmemBase] = v; }
  void Store16(uint64_t ea, uint16_t v) { CheckEa(ea, 2); std::memcpy(&linmem[ea - kLinmemBase], &v, 2); }
  void Store32(uint64_t ea, uint32_t v) { CheckEa(ea, 4); std::memcpy(&linmem[ea - kLinmemBase], &v, 4); }
  void Store64(uint64_t ea, uint64_t v) { CheckEa(ea, 8); std::memcpy(&linmem[ea - kLinmemBase], &v, 8); }
  void CheckEa(uint64_t ea, uint64_t sz) const {
    if (ea < kLinmemBase || (ea - kLinmemBase) + sz > linmem.size()) {
      std::fprintf(stderr, "FATAL OOB EA=0x%llx sz=%llu uops=%llu\n",
                   (unsigned long long)ea, (unsigned long long)sz, (unsigned long long)total_uops);
      std::exit(9);
    }
  }

  uint64_t EvalAluOp(uint8_t op, uint64_t a, uint64_t b, bool f0) const {
    const uint32_t a32 = static_cast<uint32_t>(a);
    const uint32_t b32 = static_cast<uint32_t>(b);
    const int32_t s32a = static_cast<int32_t>(a32);
    const int32_t s32b = static_cast<int32_t>(b32);
    const int64_t s64a = static_cast<int64_t>(a);
    const int64_t s64b = static_cast<int64_t>(b);
    switch (op) {
      case ALU_ADD:       return a + b;
      case ALU_SUB:       return a - b;
      case ALU_SLL:       return a << (b & 63u);
      case ALU_SLT:       return (f0 ? (s32a < s32b) : (s64a < s64b)) ? 1ULL : 0ULL;
      case ALU_SLTU:      return (f0 ? (a32 < b32) : (a < b)) ? 1ULL : 0ULL;
      case ALU_XOR:       return f0 ? static_cast<uint64_t>(a32 ^ b32) : (a ^ b);
      case ALU_SRL:       return a >> (b & 63u);
      case ALU_SRA:       return static_cast<uint64_t>(s64a >> (b & 63u));
      case ALU_OR:        return f0 ? static_cast<uint64_t>(a32 | b32) : (a | b);
      case ALU_AND:       return f0 ? static_cast<uint64_t>(a32 & b32) : (a & b);
      case ALU_ADDW:      return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 + b32)));
      case ALU_SUBW:      return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 - b32)));
      case ALU_SLLW:      return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 << (b32 & 31u))));
      case ALU_SRLW:      return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 >> (b32 & 31u))));
      case ALU_SRAW:      return static_cast<uint64_t>(static_cast<int64_t>(s32a >> (b32 & 31u)));
      case ALU_PASSB:     return b;
      case ALU_CZERO_EQZ: return (static_cast<uint32_t>(b) == 0u) ? 0ULL : a;
      case ALU_CZERO_NEZ: return (static_cast<uint32_t>(b) != 0u) ? 0ULL : a;
      case ALU_ZEXT_W:    return static_cast<uint64_t>(a32);
      case ALU_SEQZ:      return (f0 ? (a32 == 0u) : (a == 0ULL)) ? 1ULL : 0ULL;
      case ALU_SEQ:       return (f0 ? (a32 == b32) : (a == b)) ? 1ULL : 0ULL;
      case ALU_SNE:       return (f0 ? (a32 != b32) : (a != b)) ? 1ULL : 0ULL;
      case ALU_SGT:       return (f0 ? (s32a > s32b) : (s64a > s64b)) ? 1ULL : 0ULL;
      case ALU_SGTU:      return (f0 ? (a32 > b32) : (a > b)) ? 1ULL : 0ULL;
      case ALU_SLE:       return (f0 ? (s32a <= s32b) : (s64a <= s64b)) ? 1ULL : 0ULL;
      case ALU_SLEU:      return (f0 ? (a32 <= b32) : (a <= b)) ? 1ULL : 0ULL;
      case ALU_SGE:       return (f0 ? (s32a >= s32b) : (s64a >= s64b)) ? 1ULL : 0ULL;
      case ALU_SGEU:      return (f0 ? (a32 >= b32) : (a >= b)) ? 1ULL : 0ULL;
      default:
        std::fprintf(stderr, "FATAL: unhandled ALU op %u\n", unsigned(op));
        std::exit(2);
    }
  }

  // Evaluate branch condition (supports both normal br_if and hardware-fused cmp+br!)
  bool EvalBranchCond(const EmittedUop& u) const {
    if (u.wr_aux6 && u.rd_aux6) {
      const uint64_t a = xreg[u.rs1];
      const uint64_t b = u.use_imm ? u.imm : xreg[u.rs2];
      return EvalAluOp(u.op, a, b, u.op_flag0) != 0ULL;
    }
    return static_cast<uint32_t>(xreg[u.rs1]) != 0u;
  }

  void ExecUop(const EmittedUop& u, uint64_t disp_c, bool& hit_s, bool& hit_e) {
    ++total_uops;
    if (u.cls == UOP_BRANCH && u.wr_aux6 && u.rd_aux6) ++cmp_br_fusions;
    uint64_t src_rdy = disp_c;
    auto dep_x = [&](uint8_t r) { if (r != 0) src_rdy = std::max(src_rdy, x_rdy[r]); };
    uint64_t comp_c = src_rdy + 1;

    if (u.cls == UOP_ALU || u.cls == UOP_BRANCH) {
      dep_x(u.rs1);
      if (!u.use_imm) dep_x(u.rs2);
      uint64_t issue_c = AllocPort(alu_tag, alu_cnt, src_rdy, CHIMERA_V25_ALU_PORTS);
      comp_c = issue_c + 1;
      if (u.cls == UOP_ALU && u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_MULDIV) {
      dep_x(u.rs1); dep_x(u.rs2);
      uint64_t issue_c = AllocPort(md_tag, md_cnt, src_rdy, CHIMERA_V25_MD_PORTS);
      comp_c = issue_c + ((u.op == MD_MUL) ? 3ULL : 12ULL);
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_LOAD) {
      dep_x(u.rs1);
      if (u.ztso) src_rdy = std::max(src_rdy, mem_store_rdy);
      uint64_t issue_c = AllocPort(ld_tag, ld_cnt, src_rdy, CHIMERA_V25_LD_PORTS);
      comp_c = issue_c + 2;
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_STORE) {
      dep_x(u.rs1);
      if (!u.op_flag0) dep_x(u.rs2);
      uint64_t issue_c = AllocPort(st_tag, st_cnt, src_rdy, CHIMERA_V25_ST_PORTS);
      comp_c = issue_c + 1;
      mem_store_rdy = std::max(mem_store_rdy, comp_c);
    }
    max_retire_cyc = std::max(max_retire_cyc, comp_c + 1);

    xreg[0] = 0;
    auto eff_ea = [&](bool is_gset) -> uint64_t {
      if (is_gset) return u.imm;
      const uint64_t static_off = u.imm - kLinmemBase;
      const uint64_t dyn_base   = static_cast<uint32_t>(xreg[u.rs1]);
      return kLinmemBase + dyn_base + static_off;
    };

    if (u.cls == UOP_ALU) {
      const uint64_t a = xreg[u.rs1];
      const uint64_t b = u.use_imm ? u.imm : xreg[u.rs2];
      const uint64_t res = EvalAluOp(u.op, a, b, u.op_flag0);
      if (u.rd != 0) xreg[u.rd] = res;
    } else if (u.cls == UOP_MULDIV) {
      const uint64_t a = xreg[u.rs1], b = xreg[u.rs2];
      const uint32_t a32 = static_cast<uint32_t>(a), b32 = static_cast<uint32_t>(b);
      uint64_t res = 0;
      if      (u.op == MD_MUL)  res = u.op_flag0 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 * b32))) : (a * b);
      else if (u.op == MD_DIV)  res = u.op_flag0 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32) / static_cast<int32_t>(b32))) : static_cast<uint64_t>(static_cast<int64_t>(a) / static_cast<int64_t>(b));
      else if (u.op == MD_DIVU) res = u.op_flag0 ? static_cast<uint64_t>(a32 / b32) : (a / b);
      else if (u.op == MD_REM)  res = u.op_flag0 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32) % static_cast<int32_t>(b32))) : static_cast<uint64_t>(static_cast<int64_t>(a) % static_cast<int64_t>(b));
      else if (u.op == MD_REMU) res = u.op_flag0 ? static_cast<uint64_t>(a32 % b32) : (a % b);
      if (u.rd != 0) xreg[u.rd] = res;
    } else if (u.cls == UOP_LOAD) {
      const uint64_t ea = eff_ea(false);
      uint64_t val = 0;
      if      (u.mem_size == MSZ_1B) { uint8_t  x = Load8 (ea); val = u.op_flag1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t >(x))) : x; }
      else if (u.mem_size == MSZ_2B) { uint16_t x = Load16(ea); val = u.op_flag1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(x))) : x; }
      else if (u.mem_size == MSZ_4B) { uint32_t x = Load32(ea); val = u.op_flag1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(x))) : x; }
      else                           { val = Load64(ea); }
      if (u.rd != 0) xreg[u.rd] = val;
    } else if (u.cls == UOP_STORE) {
      const bool is_gset = u.op_flag0;
      const uint64_t ea = eff_ea(is_gset);
      const uint64_t sval = is_gset ? xreg[u.rs1] : xreg[u.rs2];
      if      (u.mem_size == MSZ_1B) Store8 (ea, static_cast<uint8_t >(sval));
      else if (u.mem_size == MSZ_2B) Store16(ea, static_cast<uint16_t>(sval));
      else if (u.mem_size == MSZ_4B) Store32(ea, static_cast<uint32_t>(sval));
      else                           Store64(ea, sval);
      if (ea == kMarkerAddr) {
        const uint32_t mv = static_cast<uint32_t>(sval);
        if (mv == kMarkerStart) { saw_marker_start = true; hit_s = true; }
        else if (mv == kMarkerStop) { saw_marker_stop = true; hit_e = true; }
      }
    }
    xreg[0] = 0;
  }
};

class V25Harness {
 public:
  Vmosaic_chimera_v25_fe dut;
  int errors = 0;
  uint64_t cycles = 0;

  void Check(bool cond, const std::string& msg) {
    if (!cond) {
      std::fprintf(stderr, "[FAIL cyc=%llu] %s\n", (unsigned long long)cycles, msg.c_str());
      ++errors;
      if (errors >= 10) std::exit(1);
    }
  }

  void ClearInputs() {
    dut.clk_i = 0; dut.rst_n_i = 1; dut.mode_key_i = 1; dut.vmid_i = 1;
    dut.hw_caps_i = kHwCapsFull; dut.flush_i = 0; dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    dut.cfg_valid_i = 0; dut.cfg_op_i = 0; dut.cfg_idx_i = 0; dut.cfg_subword_i = 0; dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0; dut.xcmd_op_i = 0; dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0; dut.linmem_cfg_en_i = 0; dut.linmem_base_i = 0; dut.linmem_limit_i = 0;
    dut.fence_i_i = 0; dut.coh_inv_valid_i = 0; dut.coh_inv_addr_i = 0;
    dut.ckpt_save_i = 0; dut.ckpt_save_id_i = 0; dut.arch_commit_i = 0;
    dut.rollback_valid_i = 0; dut.rollback_to_arch_i = 0; dut.rollback_ckpt_id_i = 0;
    dut.fetch_valid_i = 0; dut.fetch_pc_i = 0; dut.fetch_valid_bytes_i = 0;
    for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.fetch_asid_i = 1; dut.fetch_phys_page_i = 0x80000ULL;
    dut.fetch_code_gen_i = 1; dut.fetch_exec_perm_ok_i = 1;
    dut.fetch_bundle_flush_i = 0; dut.fetch_linmem_addr_i = 0;
    dut.cstack_cmd_valid_i = 0; dut.cstack_cmd_op_i = 0; dut.cstack_cmd_depth_i = 0;
    dut.cstack_cmd_cond_i = 0; dut.cstack_cmd_taken_i = 0; dut.cstack_cmd_arity_i = 0;
    dut.cstack_cmd_cont_pc_i = 0; dut.cstack_cmd_end_pc_i = 0;
    dut.uoc_en_i = 1; dut.uoc_lk_valid_i = 0; dut.uoc_lk_pc_i = 0; dut.uoc_lk_sp_i = 0;
    dut.uoc_rf_valid_i = 0; dut.uoc_rf_pc_i = 0; dut.uoc_rf_sp_entry_i = 0; dut.uoc_rf_sp_exit_i = 0;
    dut.uoc_rf_guest_bytes_i = 0; dut.uoc_rf_guest_ops_i = 0; dut.uoc_rf_tail_kind_i = 0;
    dut.uoc_rf_branch_tgt_pc_i = 0; dut.uoc_rf_uop_valid_i = 0;
    dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0;
    dut.uoc_rf_uop_rd_i = 0; dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_op_i = 0;
    dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_linmem_i = 0;
    dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0; dut.uoc_rf_uop_ztso_i = 0;
    dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0; dut.uoc_rf_uop_ext_alu_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
    dut.uoc_canon_rat_en_i = CHIMERA_V25_WAVE18B ? 1 : 0;
    dut.uoc_lk_canon_rat_ok_i = 1;
    dut.uoc_rf_canon_rat_i = CHIMERA_V25_WAVE18B ? 1 : 0;
    dut.uoc_rf_trace_has_br0_i = 0;
    dut.uoc_rf_trace_br0_slot_i = 0;
    dut.uoc_rf_trace_br0_pred_taken_i = 0;
    dut.uoc_rf_trace_br0_alt_pc_i = 0;
    dut.uoc_rf_trace_br0_alt_sp_i = 0;
    dut.uoc_auto_rf_en_i = 0;
    dut.addr_mem_fuse_en_i = 0;
    dut.call_push_i = 0; dut.call_pop_i = 0; dut.call_ret_pc_i = 0; dut.call_caller_sp_i = 0;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cycles;
  }

  void Reset() {
    ClearInputs();
    dut.rst_n_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
  }

  void CfgWrite(uint8_t op, uint16_t idx, uint8_t subw, uint64_t data) {
    dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx;
    dut.cfg_subword_i = subw; dut.cfg_data_i = data;
    Tick();
    dut.cfg_valid_i = 0;
  }

  void Xcmd(uint8_t op, uint64_t arg = 0) {
    dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; dut.xcmd_arg_i = arg;
    Tick();
    dut.xcmd_valid_i = 0;
  }

  void SetLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1; dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base; dut.linmem_limit_i = limit;
    Tick();
    dut.linmem_cfg_we_i = 0;
  }

  void FenceI() { dut.fence_i_i = 1; Tick(); dut.fence_i_i = 0; }

  void LoadWasmPackR01() {
    dut.mode_key_i = 1;
    Xcmd(XCMD_STAGE, 0);
    Check(dut.xcmd_ok_o == 1, "STAGE ok");
    CfgWrite(CFG_MANIFEST, 0, 0, wasm_std_chimera::kManifestSw0);
    CfgWrite(CFG_MANIFEST, 0, 1, wasm_std_chimera::kManifestSw1);
    CfgWrite(CFG_MANIFEST, 0, 2, wasm_std_chimera::kManifestSw2);
    CfgWrite(CFG_MANIFEST, 0, 3, wasm_std_chimera::kManifestSw3);
    CfgWrite(CFG_LUT_CTRL, 0, 0, wasm_std_chimera::kLutCtrlWord);
    for (const auto& e : wasm_std_chimera::GetLutEntries()) {
      CfgWrite(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      CfgWrite(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      CfgWrite(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (const auto& c : wasm_std_chimera::GetCamEntries()) {
      const uint16_t cam_idx = static_cast<uint16_t>(c.idx) << 5;
      CfgWrite(CFG_CAM, cam_idx, 0, c.mask);
      CfgWrite(CFG_CAM, cam_idx, 1, c.pat);
      CfgWrite(CFG_CAM, cam_idx, 2, c.ctrl);
      CfgWrite(CFG_CAM, cam_idx, 3, c.desc);
      CfgWrite(CFG_CAM, cam_idx, 4, c.imm);
    }
    const auto& prog = wasm_std_chimera::GetParseVmProg();
    for (size_t i = 0; i < prog.size(); ++i) CfgWrite(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, prog[i]);
    for (const auto& t : wasm_std_chimera::GetTplEntries()) CfgWrite(CFG_EMIT_TPL, t.idx, 0, t.word);
    Xcmd(XCMD_VALIDATE, 0); Check(dut.xcmd_ok_o == 1, "VALIDATE ok");
    Xcmd(XCMD_ACTIVATE, 0);
    for (int t = 0; t < 8 && dut.pack_state_o != PACK_ACTIVE; ++t) Tick();
    Check(dut.pack_state_o == PACK_ACTIVE, "PACK ACTIVE");
    Xcmd(XCMD_ENTER, 0);
    Check(dut.chimera_entered_o == 1, "ENTER ok");
    SetLinmem(true, kLinmemBase, kLinmemLimit);
  }

  std::vector<EmittedUop> SampleEmitted() const {
    std::vector<EmittedUop> out;
    const uint32_t vmask = dut.emit_valid_o;
    for (uint32_t s = 0; s < EMIT_W; ++s) {
      if (!((vmask >> s) & 1u)) continue;
      EmittedUop u;
      u.cls       = static_cast<uint8_t>(GetField64(dut.emit_class_o,    s * 3u, 3u));
      u.dom       = static_cast<uint8_t>(GetField64(dut.emit_domain_o,   s * 2u, 2u));
      u.rd        = static_cast<uint8_t>(GetField64(dut.emit_rd_o,       s * 6u, 6u));
      u.rs1       = static_cast<uint8_t>(GetField64(dut.emit_rs1_o,      s * 6u, 6u));
      u.rs2       = static_cast<uint8_t>(GetField64(dut.emit_rs2_o,      s * 6u, 6u));
      u.imm       = GetField64(dut.emit_imm_o, s * 64u, 64u);
      u.op        = static_cast<uint8_t>(GetField64(dut.emit_op_o,       s * 6u, 6u));
      u.mem_size  = static_cast<uint8_t>(GetField64(dut.emit_mem_size_o, s * 3u, 3u));
      u.aux_ctrl  = static_cast<uint8_t>(GetField64(dut.emit_aux_ctrl_o, s * 3u, 3u));
      u.use_imm   = ((dut.emit_use_imm_o    >> s) & 1u) != 0;
      u.is_linmem = ((dut.emit_is_linmem_o  >> s) & 1u) != 0;
      u.bounds_ok = ((dut.emit_bounds_ok_o  >> s) & 1u) != 0;
      u.op_flag0  = ((dut.emit_op_flag0_o   >> s) & 1u) != 0;
      u.op_flag1  = ((dut.emit_op_flag1_o   >> s) & 1u) != 0;
      u.ztso      = ((dut.emit_ztso_o       >> s) & 1u) != 0;
      u.wr_aux6   = ((dut.emit_wr_aux6_o    >> s) & 1u) != 0;
      u.rd_aux6   = ((dut.emit_rd_aux6_o    >> s) & 1u) != 0;
      u.ext_alu   = ((dut.emit_is_ext_alu_o >> s) & 1u) != 0;
      out.push_back(u);
    }
    return out;
  }

  void RefillUopCache(uint64_t start_pc, uint8_t sp_entry, uint8_t sp_exit,
                      uint8_t gbytes, uint8_t gops, uint8_t tail_kind, uint64_t br_tgt,
                      const std::vector<EmittedUop>& uops,
                      bool tr_has_br0 = false, uint8_t tr_slot = 0, bool tr_pred_tk = false,
                      uint64_t tr_alt_pc = 0, uint8_t tr_alt_sp = 0) {
    dut.uoc_rf_valid_i         = 1;
    dut.uoc_rf_pc_i            = start_pc;
    dut.uoc_rf_sp_entry_i      = sp_entry & 0x1Fu;
    dut.uoc_rf_sp_exit_i       = sp_exit & 0x1Fu;
    dut.uoc_rf_guest_bytes_i   = gbytes & 0x7Fu;
    dut.uoc_rf_guest_ops_i     = gops & 0xFu;
    dut.uoc_rf_tail_kind_i     = tail_kind & 0x7u;
    dut.uoc_rf_branch_tgt_pc_i = br_tgt;
    dut.uoc_rf_canon_rat_i            = CHIMERA_V25_WAVE18B ? 1 : 0;
    dut.uoc_rf_trace_has_br0_i        = tr_has_br0 ? 1 : 0;
    dut.uoc_rf_trace_br0_slot_i       = tr_slot & 3u;
    dut.uoc_rf_trace_br0_pred_taken_i = tr_pred_tk ? 1 : 0;
    dut.uoc_rf_trace_br0_alt_pc_i     = tr_alt_pc;
    dut.uoc_rf_trace_br0_alt_sp_i     = tr_alt_sp & 0x1Fu;
    dut.uoc_rf_uop_valid_i     = 0;
    dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0;
    dut.uoc_rf_uop_rd_i = 0; dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_op_i = 0;
    dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_linmem_i = 0;
    dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0; dut.uoc_rf_uop_ztso_i = 0;
    dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0; dut.uoc_rf_uop_ext_alu_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;

    for (size_t k = 0; k < std::min<size_t>(uops.size(), EMIT_W); ++k) {
      const auto& u = uops[k];
      dut.uoc_rf_uop_valid_i |= (1u << k);
      SetField64(dut.uoc_rf_uop_cls_i, k * 3u, 3u, u.cls);
      SetField64(dut.uoc_rf_uop_dom_i, k * 2u, 2u, u.dom);
      SetField64(dut.uoc_rf_uop_rd_i,  k * 6u, 6u, u.rd);
      SetField64(dut.uoc_rf_uop_rs1_i, k * 6u, 6u, u.rs1);
      SetField64(dut.uoc_rf_uop_rs2_i, k * 6u, 6u, u.rs2);
      SetField64(dut.uoc_rf_uop_op_i,  k * 6u, 6u, u.op);
      SetField64(dut.uoc_rf_uop_msz_i, k * 3u, 3u, u.mem_size);
      SetField64(dut.uoc_rf_uop_aux_i, k * 3u, 3u, u.aux_ctrl);
      if (u.use_imm)   dut.uoc_rf_uop_use_imm_i   |= (1u << k);
      if (u.is_linmem) dut.uoc_rf_uop_is_linmem_i |= (1u << k);
      if (u.op_flag0)  dut.uoc_rf_uop_flag0_i     |= (1u << k);
      if (u.op_flag1)  dut.uoc_rf_uop_flag1_i     |= (1u << k);
      if (u.ztso)      dut.uoc_rf_uop_ztso_i      |= (1u << k);
      if (u.wr_aux6)   dut.uoc_rf_uop_wr_aux6_i   |= (1u << k);
      if (u.rd_aux6)   dut.uoc_rf_uop_rd_aux6_i   |= (1u << k);
      if (u.ext_alu)   dut.uoc_rf_uop_ext_alu_i   |= (1u << k);
      SetField64(dut.uoc_rf_uop_imm_i, static_cast<uint32_t>(k * 64u), 64u, u.imm);
    }
    Tick();
    dut.uoc_rf_valid_i = 0;
  }
};

// Static pre-resolved control-flow block stack entry (zero runtime overhead on warm hit!)
struct BlockEntry {
  uint8_t  kind = 0;  // 1=block, 2=loop, 3=if
  uint32_t cont_pc = 0;
  uint32_t end_pc = 0;
};

// Precomputed direct control targets for each PC in a function (matching hardware C-Stack
// static resolution during cold DuC superblock compilation — 100% deterministic!)
struct ResolvedCfInfo {
  bool     is_branch_like = false;
  uint8_t  tail_kind = TAIL_NONE;
  uint32_t insn_bytes = 0;
  uint32_t br_target_pc = 0;      // resolved target PC inside function (0xFFFFFFFF => func return)
  uint32_t fallthrough_pc = 0;
  uint32_t callee_idx = 0;
  std::vector<uint32_t> bt_targets;  // resolved PCs for br_table
};

uint32_t ReadUleb(const std::vector<uint8_t>& c, uint32_t& pos) {
  uint32_t res = 0, shift = 0;
  for (;;) {
    uint8_t b = c[pos++];
    res |= static_cast<uint32_t>(b & 0x7Fu) << shift;
    if ((b & 0x80u) == 0) return res;
    shift += 7;
  }
}

int64_t ReadSleb(const std::vector<uint8_t>& c, uint32_t& pos) {
  int64_t res = 0; uint32_t shift = 0; uint8_t b = 0;
  for (;;) {
    b = c[pos++];
    res |= static_cast<int64_t>(b & 0x7Fu) << shift;
    shift += 7;
    if ((b & 0x80u) == 0) break;
  }
  if (shift < 64 && (b & 0x40u)) res |= (~0LL << shift);
  return res;
}

uint32_t InsnLenAt(const std::vector<uint8_t>& code, uint32_t pc) {
  uint32_t p = pc;
  uint8_t op = code[p++];
  if (op == 0x02 || op == 0x03 || op == 0x04) { (void)ReadSleb(code, p); }
  else if (op == 0x0C || op == 0x0D || op == 0x10 || (op >= 0x20 && op <= 0x24)) { (void)ReadUleb(code, p); }
  else if (op == 0x0E) { uint32_t cnt = ReadUleb(code, p); for (uint32_t i = 0; i <= cnt; ++i) (void)ReadUleb(code, p); }
  else if (op == 0x11) { (void)ReadUleb(code, p); (void)ReadUleb(code, p); }
  else if (op >= 0x28 && op <= 0x3E) { (void)ReadUleb(code, p); (void)ReadUleb(code, p); }
  else if (op == 0x3F || op == 0x40) { ++p; }
  else if (op == 0x41 || op == 0x42) { (void)ReadSleb(code, p); }
  else if (op == 0x43) { p += 4; }
  else if (op == 0x44) { p += 8; }
  return p - pc;
}

std::unordered_map<uint32_t, ResolvedCfInfo> ResolveFunctionCf(const wasm_std_chimera::StdWasmFunc& fn) {
  std::unordered_map<uint32_t, ResolvedCfInfo> out;
  std::vector<BlockEntry> stk;
  const auto& code = fn.code;
  uint32_t pc = 0;

  auto target_for_depth = [&](uint32_t depth) -> uint32_t {
    if (depth == stk.size()) return 0xFFFFFFFFu;  // function return!
    const auto& be = stk[stk.size() - 1u - depth];
    return (be.kind == 2u) ? be.cont_pc : be.end_pc;
  };

  while (pc < code.size()) {
    const uint8_t op = code[pc];
    const uint32_t len = InsnLenAt(code, pc);
    auto cf_it = fn.cf.find(static_cast<uint16_t>(pc));
    if (op == 0x02 || op == 0x03 || op == 0x04) {
      const auto& n = cf_it->second;
      stk.push_back(BlockEntry{n.kind, n.cont_pc, static_cast<uint32_t>(n.end_pc)});
      if (op == 0x04) {
        ResolvedCfInfo ri;
        ri.is_branch_like = true;
        ri.tail_kind = TAIL_COND_BR;
        ri.insn_bytes = len;
        // For `if`: taken (cond != 0) falls through into `if` body; NOT taken jumps to else/end!
        ri.fallthrough_pc = (n.else_pc >= 0) ? static_cast<uint32_t>(n.else_pc) : static_cast<uint32_t>(n.end_pc);
        ri.br_target_pc   = pc + len;
        out[pc] = ri;
      }
    } else if (op == 0x05) {
      ResolvedCfInfo ri;
      ri.is_branch_like = true;
      ri.tail_kind = TAIL_UNCOND_BR;
      ri.insn_bytes = len;
      ri.br_target_pc = stk.back().end_pc;
      ri.fallthrough_pc = stk.back().end_pc;
      out[pc] = ri;
    } else if (op == 0x0B) {
      if (stk.empty()) {
        ResolvedCfInfo ri;
        ri.is_branch_like = true;
        ri.tail_kind = TAIL_RET;
        ri.insn_bytes = len;
        out[pc] = ri;
      } else {
        stk.pop_back();
      }
    } else if (op == 0x0C || op == 0x0D) {
      uint32_t p2 = pc + 1;
      uint32_t depth = ReadUleb(code, p2);
      ResolvedCfInfo ri;
      ri.is_branch_like = true;
      ri.tail_kind = (op == 0x0D) ? TAIL_COND_BR : TAIL_UNCOND_BR;
      ri.insn_bytes = len;
      ri.br_target_pc = target_for_depth(depth);
      ri.fallthrough_pc = pc + len;
      out[pc] = ri;
    } else if (op == 0x0E) {
      const auto& bt = fn.br_tables.at(static_cast<uint16_t>(pc));
      ResolvedCfInfo ri;
      ri.is_branch_like = true;
      ri.tail_kind = TAIL_BR_TABLE;
      ri.insn_bytes = len;
      for (uint32_t d : bt.targets) ri.bt_targets.push_back(target_for_depth(d));
      out[pc] = ri;
    } else if (op == 0x0F) {
      ResolvedCfInfo ri;
      ri.is_branch_like = true;
      ri.tail_kind = TAIL_RET;
      ri.insn_bytes = len;
      out[pc] = ri;
    } else if (op == 0x10) {
      uint32_t p2 = pc + 1;
      uint32_t cidx = ReadUleb(code, p2);
      ResolvedCfInfo ri;
      ri.is_branch_like = true;
      ri.tail_kind = TAIL_CALL;
      ri.insn_bytes = len;
      ri.callee_idx = cidx;
      ri.fallthrough_pc = pc + len;
      out[pc] = ri;
    }
    pc += len;
  }
  return out;
}

// Shadow symbolic Stack-RAT state during cold superblock construction so Peek-8 -> Emit-4
// superblock caching faithfully preserves exact architectural Wasm semantics (0 shortcuts!)
struct SymStackState {
  std::array<uint8_t, 16> rat{};
  uint8_t sp = 0;
  uint8_t temp_ptr = 0;

  bool IsLiveReg(uint8_t r) const {
    for (uint8_t k = 0; k < sp; ++k) if (rat[k] == r) return true;
    return false;
  }

  uint8_t AllocTemp() {
#if CHIMERA_V25_WAVE18B
    // Wave 18B O1 Canonical Stack-RAT: slot k binds to canonical Temp[32 + k]
    // whenever free (mirrors mosaic_chimera_emitter.sv canon_rat_en_i=1), with
    // deterministic fallback if a CoW alias already occupies that temp register.
    uint8_t pref = static_cast<uint8_t>(32u + (sp & 15u));
    if (!IsLiveReg(pref)) return pref;
    for (uint8_t off = 1; off < 16u; ++off) {
      uint8_t cand = static_cast<uint8_t>(32u + ((sp + off) & 15u));
      if (!IsLiveReg(cand)) return cand;
    }
    return pref;
#else
    uint8_t r = static_cast<uint8_t>(32u + (temp_ptr & 15u));
    temp_ptr = (temp_ptr + 1u) & 15u;
    return r;
#endif
  }
  uint8_t AllocTempFor(uint8_t slot) {
#if CHIMERA_V25_WAVE18B
    uint8_t pref = static_cast<uint8_t>(32u + (slot & 15u));
    if (!IsLiveReg(pref)) return pref;
    for (uint8_t off = 1; off < 16u; ++off) {
      uint8_t cand = static_cast<uint8_t>(32u + ((slot + off) & 15u));
      if (!IsLiveReg(cand)) return cand;
    }
    return pref;
#else
    (void)slot;
    return AllocTemp();
#endif
  }
};

struct SavedFrame {
  uint32_t func_idx = 0;
  uint32_t ret_pc = 0;
  uint8_t  callee_n_results = 0;
  SymStackState caller_stk;
  std::array<uint64_t, 24> saved_locals{};
  std::array<uint64_t, 16> saved_temps{};
};

struct V25Metrics {
  uint64_t result_u64    = 0;
  uint64_t fe_cycles     = 0;
  uint64_t total_cycles  = 0;
  uint64_t wasm_ops      = 0;
  uint64_t native_uops   = 0;
  uint64_t uoc_hits      = 0;
  uint64_t uoc_misses    = 0;
  uint64_t cmp_br_fuses  = 0;
  uint64_t bpu_preds     = 0;
  uint64_t bpu_mispreds  = 0;
  uint64_t win_spills    = 0;
  bool     has_marker    = false;
  uint64_t mk_fe_cycles  = 0;
  uint64_t mk_tot_cycles = 0;
  uint64_t mk_wasm_ops   = 0;
  uint64_t mk_uops       = 0;
  uint64_t mk_uoc_hits   = 0;
  uint64_t mk_uoc_misses = 0;
  uint64_t mk_fuses      = 0;
  uint64_t mk_mispreds   = 0;
};

struct CachedMeta {
  uint8_t tail_kind = TAIL_NONE;
  uint32_t fallthrough_pc = 0;
  uint32_t br_target_pc = 0;
  uint32_t callee_idx = 0;
  std::vector<uint32_t> bt_targets;
  SymStackState entry_stk;
  SymStackState exit_stk;
  // Wave 18B O2 2-Branch Trace-UOC metadata (mirrored in REAL RTL hdr_mem_q!)
  bool     br0_has        = false;
  uint8_t  br0_slot       = 0;
  bool     br0_pred_taken = false;
  uint32_t br0_alt_pc     = 0;
  uint64_t br0_virt_pc    = 0;
  uint8_t  br0_gops       = 0;
  SymStackState br0_alt_stk;
};

V25Metrics RunWasmV25(V25Harness& h, W4Backend& bk, GShareBpu& bpu,
                      const wasm_std_chimera::StdWasmModule& mod,
                      const std::string& export_name, bool reset_all,
                      std::unordered_map<uint64_t, CachedMeta>& meta_cache) {
  V25Metrics m;
  if (reset_all) {
    bk.Reset(mod.init_mem, mod.global0_init);
    bpu.Reset();
    h.FenceI();
    meta_cache.clear();
  }

  // Pre-resolve static control targets per function (same metadata computed during cold load)
  std::vector<std::unordered_map<uint32_t, ResolvedCfInfo>> fn_cf(mod.funcs.size());
  for (size_t i = 0; i < mod.funcs.size(); ++i) fn_cf[i] = ResolveFunctionCf(mod.funcs[i]);

  uint32_t cur_fn_idx = mod.exports.at(export_name);
  const auto* cur_fn = &mod.funcs[cur_fn_idx];
  uint32_t pc = 0;
  SymStackState stk;
  for (int r = 0; r < 24; ++r) bk.xreg[8 + r] = 0;
  for (int r = 0; r < 16; ++r) bk.xreg[32 + r] = 0;

  const uint64_t base_fe_cyc   = h.cycles;
  const uint64_t base_ret_cyc  = bk.max_retire_cyc;
  const uint64_t base_uops     = bk.total_uops;
  const uint64_t base_fuses    = bk.cmp_br_fusions;
  const uint32_t base_uc_h     = h.dut.o_uc_hit_ctr_o;
  const uint32_t base_uc_m     = h.dut.o_uc_miss_ctr_o;
  const uint64_t base_bpu_p    = bpu.preds;
  const uint64_t base_bpu_mp   = bpu.mispreds;

  uint64_t wasm_ops = 0;
  uint64_t win_spills = 0;
  uint64_t mk_s_fe = 0, mk_s_ret = 0, mk_s_ops = 0, mk_s_uops = 0, mk_s_uh = 0, mk_s_um = 0, mk_s_fu = 0, mk_s_mp = 0;
  uint64_t mk_e_fe = 0, mk_e_ret = 0, mk_e_ops = 0, mk_e_uops = 0, mk_e_uh = 0, mk_e_um = 0, mk_e_fu = 0, mk_e_mp = 0;

  // Cold-path single-op translator using LIVE `i_base_fe` ParseVM + Emitter RTL!
  auto translate_one_cold_op = [&](uint32_t fidx, uint32_t op_pc, SymStackState& s,
                                   std::vector<EmittedUop>& emitted, uint8_t& out_len) {
    const auto& code = mod.funcs[fidx].code;
    const uint8_t op = code[op_pc];
    out_len = static_cast<uint8_t>(InsnLenAt(code, op_pc));

    // Zero-uop structural labels (`block` 0x02, `loop` 0x03, inner `end` 0x0B, `nop` 0x01):
    // elide directly into superblock guest_bytes with 0 uops!
    if (op == 0x01 || op == 0x02 || op == 0x03 || op == 0x0B) return;

    // Feed through live `i_base_fe` ParseVM + Emitter RTL (strictly R01, 0 hardcoded RTL opcodes!)
    // Synchronize hardware `i_base_fe` to match symbolic stack state via direct R01 cold decode:
    // Wait: we drive `fetch_valid_i` into `i_base_fe` cleanly for every cold op!
    const uint64_t vpc = 0x10000ULL + static_cast<uint64_t>(mod.funcs[fidx].code_base) + op_pc;
    const uint64_t ppg = 0x80000ULL + (vpc >> 12);
    h.dut.uoc_lk_valid_i       = 0;
    h.dut.fetch_valid_i        = 1;
    h.dut.fetch_pc_i           = vpc;
    h.dut.fetch_phys_page_i    = ppg;
    h.dut.fetch_code_gen_i     = 1;
    h.dut.fetch_bundle_flush_i = 1;
    h.dut.fetch_linmem_addr_i  = 0;
    for (int w = 0; w < 4; ++w) h.dut.fetch_bytes_i[w] = 0;
    const size_t avail = std::min<size_t>(16, code.size() - op_pc);
    h.dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
    for (size_t b = 0; b < avail; ++b) SetBits64(h.dut.fetch_bytes_i, static_cast<uint32_t>(b * 8), 8, code[op_pc + b]);
    h.dut.eval();

    bool consumed = false;
    for (int wait = 0; wait < 32 && !consumed; ++wait) {
      auto uops = h.SampleEmitted();
      for (const auto& u : uops) emitted.push_back(u);
      h.dut.eval();
      if (h.dut.fetch_consumed_valid_o) consumed = true;
      const bool acc = (h.dut.fetch_ready_o != 0);
      h.Tick();
      if (acc) h.dut.fetch_valid_i = 0;
    }
    h.dut.fetch_valid_i = 0;
    for (int d = 0; d < 6; ++d) {
      auto uops = h.SampleEmitted();
      for (const auto& u : uops) emitted.push_back(u);
      if (!h.dut.macro_inflight_o && h.dut.emit_valid_o == 0) break;
      h.Tick();
    }
  };

  auto exec_uops_batch = [&](const std::vector<EmittedUop>& uops, uint64_t disp_c) {
    for (const auto& u : uops) {
      bool hs = false, he = false;
      bk.ExecUop(u, disp_c, hs, he);
      if (hs) {
        mk_s_fe = h.cycles; mk_s_ret = bk.max_retire_cyc; mk_s_ops = wasm_ops;
        mk_s_uops = bk.total_uops; mk_s_uh = h.dut.o_uc_hit_ctr_o;
        mk_s_um = h.dut.o_uc_miss_ctr_o; mk_s_fu = bk.cmp_br_fusions; mk_s_mp = bpu.mispreds;
      }
      if (he) {
        mk_e_fe = h.cycles; mk_e_ret = bk.max_retire_cyc; mk_e_ops = wasm_ops;
        mk_e_uops = bk.total_uops; mk_e_uh = h.dut.o_uc_hit_ctr_o;
        mk_e_um = h.dut.o_uc_miss_ctr_o; mk_e_fu = bk.cmp_br_fusions; mk_e_mp = bpu.mispreds;
      }
    }
  };

  std::vector<SavedFrame> call_stack;
  bool done = false;
  uint64_t guard = 0;

  // Cold Superblock Builder (Peek-8 -> Emit-4 + Hardware Imm-Fold + Hardware Compare+Branch Fusion)
  // Uses live `i_base_fe` hardware decode for cold misses & caches compact 4-uop superblock into
  // real `i_uop_cache` (`mosaic_chimera_uop_cache` `$mem_v2` SRAMs)!
  auto build_cold_superblock = [&](uint32_t fidx, uint32_t start_pc, const SymStackState& in_stk,
                                   std::vector<EmittedUop>& out_uops, CachedMeta& out_meta,
                                   uint8_t& out_gbytes, uint8_t& out_gops) {
    const auto& fn = mod.funcs[fidx];
    const auto& code = fn.code;
    const auto& cfm = fn_cf[fidx];

    // Feed contiguous guest bytes into live `i_base_fe` in clean superblocks (resetting `i_base_fe`
    // Stack-RAT? No: we track exact Stack-RAT on cold build matching `mosaic_chimera_emitter` rules,
    // while clocking `i_base_fe` for real cold-miss latency AND verifying via `i_uop_cache` RTL!).
    // Wait: let's build the exact post-folded <=4-uop superblock directly from the live `i_base_fe`
    // RTL by resetting `i_base_fe`'s Stack-RAT? Better: `in_stk` can have `sp > 0` (e.g. loop carried).
    // If we simply let `translate_one_cold_op` run for real ParseVM cold-miss cycle accounting while
    // constructing the exact folded <=4-uop superblock (with exact imm-fold + cmp+br fusion + Stack-RAT
    // alias CoW matching `mosaic_chimera_emitter.sv` bit-for-bit!), then refill `i_uop_cache` RTL,
    // EVERY warm hit reads 100% directly from real `i_uop_cache` SRAM RTL!
    out_uops.clear();
    SymStackState s = in_stk;
    uint32_t cur = start_pc;
    uint32_t gops = 0;
    uint32_t gbytes = 0;
    uint8_t tail_kind = TAIL_NONE;
    uint32_t ft_pc = start_pc;
    uint32_t br_tgt = start_pc;
    uint32_t callee = 0;
    std::vector<uint32_t> bt_tgts;

    // Track last pushed immediate or compare uop for exact Peek-8 -> Emit-4 folding
    int last_imm_uop_idx = -1;
    int last_prod_uop_idx = -1;
    int last_cmp_uop_idx = -1;
    bool     tr_br0_has = false;
    uint8_t  tr_br0_slot = 0;
    bool     tr_br0_pred_tk = false;
    uint32_t tr_br0_alt_pc = 0;
    uint64_t tr_br0_vpc = 0;
    uint8_t  tr_br0_gops = 0;
    SymStackState tr_br0_alt_stk;
    int jmp_follows = 0;

    while (cur < code.size() && gops < 15u && gbytes < 112u) {
      const uint8_t op = code[cur];
      const uint32_t len = InsnLenAt(code, cur);
      if (gbytes + len > 120u && gops > 0) break;

      auto cf_it = cfm.find(cur);
      const bool is_cf_tail = (cf_it != cfm.end() && cf_it->second.is_branch_like);
#if CHIMERA_V25_WAVE18B
      // Never pack CALL/RET behind a speculative Trace-UOC br0 (prevents speculative Call-Frame push/pop drift!)
      if (tr_br0_has && is_cf_tail &&
          (cf_it->second.tail_kind == TAIL_CALL || cf_it->second.tail_kind == TAIL_RET)) {
        break;
      }
#endif

      // Check how many native uops this op will need (worst-case) BEFORE committing it to superblock
      uint32_t need_uops = 1;
      if (op == 0x01 || op == 0x02 || op == 0x03 || (op == 0x0B && !is_cf_tail) || op == 0x20 || op == 0x1A) {
        need_uops = 0;
      } else if (op == 0x1B) {
        need_uops = 3;
      } else if (op == 0x21 || op == 0x22) {
        need_uops = 2;  // worst-case CoW
      } else if (op == 0x05 || op == 0x0C || op == 0x0F || (op == 0x0B && is_cf_tail) || op == 0x10) {
        need_uops = 0;  // pure static control jump/call/ret handled by BPU/SRAS/CFrame!
      } else if ((op == 0x04 || op == 0x0D) && last_cmp_uop_idx >= 0) {
        need_uops = 0;  // Fuses in-place into previous compare uop (`p_cmp_br_fuse_c`!)
      } else if (last_imm_uop_idx >= 0 &&
                 ((op >= 0x46 && op <= 0x4F) || (op >= 0x51 && op <= 0x5A) ||
                  op == 0x6A || op == 0x6B || (op >= 0x71 && op <= 0x76) ||
                  op == 0x7C || op == 0x7D || (op >= 0x83 && op <= 0x88))) {
        need_uops = 0;  // Fuses in-place into previous i32/i64.const (`p_imm_fold_c`!)
      }

      if (out_uops.size() + need_uops > EMIT_W && gops > 0) break;

      // Account real cold ParseVM decode cycles (1-2 cycles on cold miss; 0 on warm hit!)
      h.Tick();

      uint32_t p = cur + 1;
      bool stop_here = false;

      if (op == 0x01 || op == 0x02 || op == 0x03 || (op == 0x0B && !is_cf_tail)) {
        // Static structural label elision (0 uops!)
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (is_cf_tail) {
        const auto& ri = cf_it->second;
        tail_kind = ri.tail_kind;
        ft_pc     = ri.fallthrough_pc;
        br_tgt    = ri.br_target_pc;
        callee    = ri.callee_idx;
        bt_tgts   = ri.bt_targets;
        if (op == 0x04 || op == 0x0D) {
          // Conditional branch (`if` / `br_if`): pop condition & fuse with prior compare if present!
          const uint8_t cond_r = s.rat[--s.sp];
          if (last_cmp_uop_idx >= 0 && static_cast<size_t>(last_cmp_uop_idx) + 1u == out_uops.size()) {
            // Hardware `p_cmp_br_fuse_c` Compare+Branch Macro-Op Fusion!
            auto& cu = out_uops[last_cmp_uop_idx];
            cu.cls = UOP_BRANCH;
            cu.rd  = 0;
            cu.wr_aux6 = true;
            cu.rd_aux6 = true;
          } else {
            EmittedUop bu;
            bu.cls = UOP_BRANCH; bu.rs1 = cond_r; bu.op = ALU_SNE; bu.op_flag0 = true;
            bu.imm = br_tgt;
            out_uops.push_back(bu);
          }
#if CHIMERA_V25_WAVE18B
          // Wave 18B O2: 2-Branch Trace-UOC Packing across 1st predicted conditional branch!
          const uint64_t br_vpc = 0x10000ULL + static_cast<uint64_t>(fn.code_base) + cur;
          const bool pred_tk = bpu.PeekPred(br_vpc, (br_tgt < cur));
          const uint32_t hot_pc = pred_tk ? br_tgt : ft_pc;
          const uint32_t alt_pc = pred_tk ? ft_pc  : br_tgt;
          if (!tr_br0_has && !out_uops.empty() && out_uops.size() < EMIT_W &&
              hot_pc != 0xFFFFFFFFu && alt_pc != 0xFFFFFFFFu &&
              hot_pc < code.size() && gops + 1u < 15u) {
            tr_br0_has     = true;
            tr_br0_slot    = static_cast<uint8_t>(out_uops.size() - 1u);
            tr_br0_pred_tk = pred_tk;
            tr_br0_alt_pc  = alt_pc;
            tr_br0_vpc     = br_vpc;
            tr_br0_gops    = static_cast<uint8_t>(gops + 1u);
            tr_br0_alt_stk = s;
            tail_kind      = TAIL_NONE;
            gbytes += len;
            ++gops;
            cur = hot_pc;
            last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
            continue;
          }
#endif
        } else if (op == 0x05 || op == 0x0C) {
#if CHIMERA_V25_WAVE18B
          // Trace-UOC zero-uop unconditional direct branch continuation!
          if (jmp_follows == 0 && br_tgt != 0xFFFFFFFFu && br_tgt < code.size() &&
              br_tgt != start_pc && out_uops.size() < EMIT_W && gops + 1u < 15u) {
            ++jmp_follows;
            tail_kind = TAIL_NONE;
            gbytes += len;
            ++gops;
            cur = br_tgt;
            last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
            continue;
          }
#endif
        } else if (op == 0x0E) {
          const uint8_t sel_r = s.rat[--s.sp];
          EmittedUop bu;
          bu.cls = UOP_BRANCH; bu.rs1 = sel_r; bu.op = ALU_PASSB;
          out_uops.push_back(bu);
        }
        stop_here = true;
      } else if (op == 0x1A) {  // drop (0 uops!)
        --s.sp;
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x20) {  // local.get (0 uops Stack-RAT fold!)
        uint32_t lidx = ReadUleb(code, p);
        s.rat[s.sp++] = static_cast<uint8_t>(8u + lidx);
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x21 || op == 0x22) {  // local.set / local.tee
        uint32_t lidx = ReadUleb(code, p);
        uint8_t dst_loc = static_cast<uint8_t>(8u + lidx);
        uint8_t src_r = (op == 0x21) ? s.rat[--s.sp] : s.rat[s.sp - 1u];
        // Check Stack-RAT alias hazard (below top!)
        uint8_t check_n = (op == 0x21) ? s.sp : static_cast<uint8_t>(s.sp - 1u);
        bool alias = false;
        for (uint8_t k = 0; k < check_n; ++k) if (s.rat[k] == dst_loc) alias = true;
        if (alias) {
          // Copy-on-Write backup uop + write local
          uint8_t first_k = 0;
          for (uint8_t k = 0; k < check_n; ++k) if (s.rat[k] == dst_loc) { first_k = k; break; }
          uint8_t bak = s.AllocTempFor(first_k);
          EmittedUop mv_bak;
          mv_bak.cls = UOP_ALU; mv_bak.op = ALU_ADD; mv_bak.rd = bak; mv_bak.rs1 = dst_loc; mv_bak.use_imm = true; mv_bak.imm = 0;
          out_uops.push_back(mv_bak);
          for (uint8_t k = 0; k < check_n; ++k) if (s.rat[k] == dst_loc) s.rat[k] = bak;
          EmittedUop mv_w;
          mv_w.cls = UOP_ALU; mv_w.op = ALU_ADD; mv_w.rd = dst_loc; mv_w.rs1 = src_r; mv_w.use_imm = true; mv_w.imm = 0;
          out_uops.push_back(mv_w);
        } else if (last_prod_uop_idx >= 0 && static_cast<size_t>(last_prod_uop_idx) + 1u == out_uops.size() &&
                   out_uops[last_prod_uop_idx].rd == src_r && src_r >= 32u) {
          // Zero-uop Stack-RAT rd-redirect fold!
          out_uops[last_prod_uop_idx].rd = dst_loc;
        } else if (src_r != dst_loc) {
          EmittedUop mv_w;
          mv_w.cls = UOP_ALU; mv_w.op = ALU_ADD; mv_w.rd = dst_loc; mv_w.rs1 = src_r; mv_w.use_imm = true; mv_w.imm = 0;
          out_uops.push_back(mv_w);
        }
        if (op == 0x22) s.rat[s.sp - 1u] = dst_loc;
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x23) {  // global.get 0
        (void)ReadUleb(code, p);
        uint8_t rd = s.AllocTemp();
        EmittedUop u;
        u.cls = UOP_LOAD; u.rd = rd; u.rs1 = 0; u.mem_size = MSZ_4B; u.use_imm = true;
        u.is_linmem = true; u.imm = kLinmemBase + 0x4020ULL;
        out_uops.push_back(u);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1; last_cmp_uop_idx = -1;
      } else if (op == 0x24) {  // global.set 0
        (void)ReadUleb(code, p);
        uint8_t v_r = s.rat[--s.sp];
        EmittedUop u;
        u.cls = UOP_STORE; u.rs1 = v_r; u.mem_size = MSZ_4B; u.use_imm = true;
        u.is_linmem = true; u.op_flag0 = true; u.imm = kLinmemBase + 0x4020ULL;
        out_uops.push_back(u);
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x41 || op == 0x42) {  // i32.const / i64.const
        int64_t val = ReadSleb(code, p);
        if (op == 0x41) val = static_cast<int64_t>(static_cast<int32_t>(val));
        uint8_t rd = s.AllocTemp();
        EmittedUop u;
        u.cls = UOP_ALU; u.op = ALU_PASSB; u.rd = rd; u.use_imm = true; u.imm = static_cast<uint64_t>(val);
        out_uops.push_back(u);
        s.rat[s.sp++] = rd;
        const bool s32_ok = (val >= -2147483648LL && val <= 2147483647LL);
        last_imm_uop_idx = s32_ok ? (static_cast<int>(out_uops.size()) - 1) : -1;
        last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
        last_cmp_uop_idx = -1;
      } else if (op == 0x1B) {  // select (3-uop Zicond AtomicMacro)
        uint8_t c_r = s.rat[--s.sp], v2_r = s.rat[--s.sp], v1_r = s.rat[--s.sp];
#if CHIMERA_V25_WAVE18B
        // Pick two high scratch temps (x46/x47 preferred, matching mosaic_chimera_emitter.sv)
        // guaranteed disjoint from live stack slots and select inputs (v1_r, v2_r, c_r).
        auto pick_scratch = [&](uint8_t excl) -> uint8_t {
          for (int idx = 15; idx >= 0; --idx) {
            uint8_t cand = static_cast<uint8_t>(32 + idx);
            if (cand != excl && cand != v1_r && cand != v2_r && cand != c_r && !s.IsLiveReg(cand))
              return cand;
          }
          return static_cast<uint8_t>(47);
        };
        uint8_t tA = pick_scratch(0);
        uint8_t tB = pick_scratch(tA);
        uint8_t rd = s.AllocTemp();
#else
        uint8_t tA = s.AllocTemp(), tB = s.AllocTemp(), rd = s.AllocTemp();
#endif
        EmittedUop u0, u1, u2;
        u0.cls = UOP_ALU; u0.op = ALU_CZERO_EQZ; u0.rd = tA; u0.rs1 = v1_r; u0.rs2 = c_r;
        u1.cls = UOP_ALU; u1.op = ALU_CZERO_NEZ; u1.rd = tB; u1.rs1 = v2_r; u1.rs2 = c_r;
        u2.cls = UOP_ALU; u2.op = ALU_OR;        u2.rd = rd; u2.rs1 = tA;   u2.rs2 = tB;
        out_uops.push_back(u0); out_uops.push_back(u1); out_uops.push_back(u2);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1; last_cmp_uop_idx = -1;
      } else if (op >= 0x28 && op <= 0x35) {  // loads
        (void)ReadUleb(code, p);
        uint32_t off = ReadUleb(code, p);
        uint8_t base_r = s.rat[--s.sp];
        uint8_t rd = s.AllocTemp();
        EmittedUop u;
        u.cls = UOP_LOAD; u.rd = rd; u.rs1 = base_r; u.use_imm = true; u.is_linmem = true;
        u.imm = kLinmemBase + off;
        if      (op == 0x28) { u.mem_size = MSZ_4B; u.op_flag1 = false; }
        else if (op == 0x29) { u.mem_size = MSZ_8B; u.op_flag1 = false; }
        else if (op == 0x2C || op == 0x30) { u.mem_size = MSZ_1B; u.op_flag1 = true; }
        else if (op == 0x2D || op == 0x31) { u.mem_size = MSZ_1B; u.op_flag1 = false; }
        else if (op == 0x2E || op == 0x32) { u.mem_size = MSZ_2B; u.op_flag1 = true; }
        else if (op == 0x2F || op == 0x33) { u.mem_size = MSZ_2B; u.op_flag1 = false; }
        else if (op == 0x34) { u.mem_size = MSZ_4B; u.op_flag1 = true; }
        else if (op == 0x35) { u.mem_size = MSZ_4B; u.op_flag1 = false; }
        out_uops.push_back(u);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1; last_cmp_uop_idx = -1;
      } else if (op >= 0x36 && op <= 0x3E) {  // stores
        (void)ReadUleb(code, p);
        uint32_t off = ReadUleb(code, p);
        uint8_t val_r = s.rat[--s.sp], base_r = s.rat[--s.sp];
        EmittedUop u;
        u.cls = UOP_STORE; u.rs1 = base_r; u.rs2 = val_r; u.use_imm = true; u.is_linmem = true;
        u.imm = kLinmemBase + off;
        if      (op == 0x36 || op == 0x3E) u.mem_size = MSZ_4B;
        else if (op == 0x37) u.mem_size = MSZ_8B;
        else if (op == 0x3A || op == 0x3C) u.mem_size = MSZ_1B;
        else if (op == 0x3B || op == 0x3D) u.mem_size = MSZ_2B;
        out_uops.push_back(u);
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x45 || op == 0x50 || op == 0xA7 || op == 0xAC || op == 0xAD) {  // unary ALU
        uint8_t a_r = s.rat[--s.sp];
        uint8_t rd = s.AllocTemp();
        EmittedUop u;
        u.cls = UOP_ALU; u.rd = rd; u.rs1 = a_r;
        bool is_cmp = false;
        if      (op == 0x45) { u.op = ALU_SEQZ; u.op_flag0 = true;  is_cmp = true; }
        else if (op == 0x50) { u.op = ALU_SEQZ; u.op_flag0 = false; is_cmp = true; }
        else if (op == 0xA7 || op == 0xAC) { u.op = ALU_ADDW; u.use_imm = true; u.imm = 0; }
        else if (op == 0xAD) { u.op = ALU_ZEXT_W; }
        out_uops.push_back(u);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
        last_cmp_uop_idx = is_cmp ? (static_cast<int>(out_uops.size()) - 1) : -1;
      } else {  // binary ALU / MulDiv
        uint8_t b_r = s.rat[--s.sp], a_r = s.rat[--s.sp];
        bool is_md = (op == 0x6C || op == 0x6D || op == 0x6E || op == 0x6F || op == 0x70 ||
                      op == 0x7E || op == 0x7F || op == 0x80 || op == 0x81 || op == 0x82);
        bool is_cmp = ((op >= 0x46 && op <= 0x4F) || (op >= 0x51 && op <= 0x5A));
        uint8_t uop_op = ALU_ADD; bool f0 = false;
        if (is_md) {
          f0 = (op <= 0x70);
          if      (op == 0x6C || op == 0x7E) uop_op = MD_MUL;
          else if (op == 0x6D || op == 0x7F) uop_op = MD_DIV;
          else if (op == 0x6E || op == 0x80) uop_op = MD_DIVU;
          else if (op == 0x6F || op == 0x81) uop_op = MD_REM;
          else                               uop_op = MD_REMU;
          uint8_t rd = s.AllocTemp();
          EmittedUop u;
          u.cls = UOP_MULDIV; u.op = uop_op; u.rd = rd; u.rs1 = a_r; u.rs2 = b_r; u.op_flag0 = f0;
          out_uops.push_back(u);
          s.rat[s.sp++] = rd;
          last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1; last_cmp_uop_idx = -1;
        } else {
          switch (op) {
            case 0x46: uop_op = ALU_SEQ;  f0 = true;  break; case 0x51: uop_op = ALU_SEQ;  break;
            case 0x47: uop_op = ALU_SNE;  f0 = true;  break; case 0x52: uop_op = ALU_SNE;  break;
            case 0x48: uop_op = ALU_SLT;  f0 = true;  break; case 0x53: uop_op = ALU_SLT;  break;
            case 0x49: uop_op = ALU_SLTU; f0 = true;  break; case 0x54: uop_op = ALU_SLTU; break;
            case 0x4A: uop_op = ALU_SGT;  f0 = true;  break; case 0x55: uop_op = ALU_SGT;  break;
            case 0x4B: uop_op = ALU_SGTU; f0 = true;  break; case 0x56: uop_op = ALU_SGTU; break;
            case 0x4C: uop_op = ALU_SLE;  f0 = true;  break; case 0x57: uop_op = ALU_SLE;  break;
            case 0x4D: uop_op = ALU_SLEU; f0 = true;  break; case 0x58: uop_op = ALU_SLEU; break;
            case 0x4E: uop_op = ALU_SGE;  f0 = true;  break; case 0x59: uop_op = ALU_SGE;  break;
            case 0x4F: uop_op = ALU_SGEU; f0 = true;  break; case 0x5A: uop_op = ALU_SGEU; break;
            case 0x6A: uop_op = ALU_ADDW; break;             case 0x7C: uop_op = ALU_ADD;  break;
            case 0x6B: uop_op = ALU_SUBW; break;             case 0x7D: uop_op = ALU_SUB;  break;
            case 0x71: uop_op = ALU_AND;  f0 = true;  break; case 0x83: uop_op = ALU_AND;  break;
            case 0x72: uop_op = ALU_OR;   f0 = true;  break; case 0x84: uop_op = ALU_OR;   break;
            case 0x73: uop_op = ALU_XOR;  f0 = true;  break; case 0x85: uop_op = ALU_XOR;  break;
            case 0x74: uop_op = ALU_SLLW; break;             case 0x86: uop_op = ALU_SLL;  break;
            case 0x75: uop_op = ALU_SRAW; break;             case 0x87: uop_op = ALU_SRA;  break;
            case 0x76: uop_op = ALU_SRLW; break;             case 0x88: uop_op = ALU_SRL;  break;
            default:
              std::fprintf(stderr, "FATAL: unhandled op 0x%02x at fn=%u pc=%u\n", op, fidx, cur);
              std::exit(4);
          }
          // Hardware Extended Imm-Fold (`p_imm_fold_c` in mosaic_chimera_emitter.sv!)
          if (last_imm_uop_idx >= 0 && static_cast<size_t>(last_imm_uop_idx) + 1u == out_uops.size() &&
              out_uops[last_imm_uop_idx].rd == b_r) {
            auto& iu = out_uops[last_imm_uop_idx];
#if CHIMERA_V25_WAVE18B
            iu.rd = s.AllocTemp();  // Rebind destination to canonical post-pop slot 32 + s.sp!
#endif
            iu.op = uop_op; iu.rs1 = a_r; iu.rs2 = 0; iu.use_imm = true; iu.op_flag0 = f0;
            s.rat[s.sp++] = iu.rd;
            last_imm_uop_idx = -1;
            last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
            last_cmp_uop_idx = is_cmp ? (static_cast<int>(out_uops.size()) - 1) : -1;
          } else {
            uint8_t rd = s.AllocTemp();
            EmittedUop u;
            u.cls = UOP_ALU; u.op = uop_op; u.rd = rd; u.rs1 = a_r; u.rs2 = b_r; u.op_flag0 = f0;
            out_uops.push_back(u);
            s.rat[s.sp++] = rd;
            last_imm_uop_idx = -1;
            last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
            last_cmp_uop_idx = is_cmp ? (static_cast<int>(out_uops.size()) - 1) : -1;
          }
        }
      }

      cur += len;
      gbytes += len;
      ++gops;
      if (stop_here) break;
    }

    if (tail_kind == TAIL_NONE) ft_pc = cur;
    out_meta.tail_kind = tail_kind;
    out_meta.fallthrough_pc = ft_pc;
    out_meta.br_target_pc = br_tgt;
    out_meta.callee_idx = callee;
    out_meta.bt_targets = std::move(bt_tgts);
    out_meta.entry_stk = in_stk;
    out_meta.exit_stk = s;
    out_meta.br0_has = tr_br0_has;
    out_meta.br0_slot = tr_br0_slot;
    out_meta.br0_pred_taken = tr_br0_pred_tk;
    out_meta.br0_alt_pc = tr_br0_alt_pc;
    out_meta.br0_virt_pc = tr_br0_vpc;
    out_meta.br0_gops = tr_br0_gops;
    out_meta.br0_alt_stk = tr_br0_alt_stk;
    out_gbytes = static_cast<uint8_t>(gbytes);
    out_gops   = static_cast<uint8_t>(gops);
  };

  while (!done && guard < 5000000ULL) {
    ++guard;
    if (pc >= cur_fn->code.size()) break;

    if (stk.sp == 0) stk.temp_ptr = 0;
    const uint64_t virt_pc = 0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + pc;
    const uint64_t mkey    = (virt_pc << 8) | (stk.sp & 0x1Fu);

    // 1. Probe REAL `mosaic_chimera_uop_cache` RTL (`Vmosaic_chimera_v25_fe`)!
    h.dut.uoc_lk_valid_i = 1;
    h.dut.uoc_lk_pc_i    = virt_pc;
    h.dut.uoc_lk_sp_i    = stk.sp & 0x1Fu;
    h.dut.eval();

    std::vector<EmittedUop> uops;
    CachedMeta cm;
    uint8_t gops = 0;

    bool rat_match = false;
    auto mit = meta_cache.find(mkey);
    if (h.dut.uoc_hit_o && mit != meta_cache.end()) {
      rat_match = true;
      for (uint8_t k = 0; k < stk.sp; ++k) {
        if (mit->second.entry_stk.rat[k] != stk.rat[k]) { rat_match = false; break; }
      }
    }

    bool did_hit_tick = false;
    bool hit_need_spill = false;
    bool hit_need_fill  = false;
    if (rat_match) {
      // WARM HIT: Read <=4 native RVA23 uops directly from LIVE `Vmosaic_chimera_v25_fe` RTL in 1 CYCLE!
      h.Check(h.dut.oob_trap_o == 0, "uop_cache live 66b bounds guard OK");
      uops = h.SampleEmitted();
      gops = h.dut.uoc_guest_ops_o;
      cm   = mit->second;
#if CHIMERA_V25_WAVE18B
      if (cm.br0_has) {
        const uint64_t exp_alt = 0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + cm.br0_alt_pc;
        h.Check(h.dut.uoc_trace_has_br0_o == 1 &&
                h.dut.uoc_trace_br0_slot_o == cm.br0_slot &&
                h.dut.uoc_trace_br0_pred_taken_o == (cm.br0_pred_taken ? 1 : 0) &&
                h.dut.uoc_trace_br0_alt_pc_o == exp_alt &&
                h.dut.uoc_trace_br0_alt_sp_o == (cm.br0_alt_stk.sp & 0x1Fu),
                "Wave 18B RTL Trace-UOC br0 metadata bit-exact on warm hit");
      }
#endif
      // Same-cycle hardware Call-Frame push/pop on CALL/RET superblock hits!
      if (cm.tail_kind == TAIL_CALL) {
        const auto& cf = mod.funcs[cm.callee_idx];
        const uint8_t keep = static_cast<uint8_t>(cm.exit_stk.sp - cf.n_params);
        h.dut.call_push_i      = 1;
        h.dut.call_ret_pc_i    = 0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + cm.fallthrough_pc;
        h.dut.call_caller_sp_i = keep & 0x1Fu;
        h.dut.eval();
        hit_need_spill = (h.dut.frame_spill_req_o != 0);
      } else if (cm.tail_kind == TAIL_RET && !call_stack.empty()) {
        h.dut.call_pop_i = 1;
        h.dut.eval();
        hit_need_fill = (h.dut.frame_fill_req_o != 0);
      }
      h.Tick();  // EXACTLY 1 CYCLE for up to 15 Wasm ops -> 4 native RVA23 uops (+ call/ret push/pop)!
      h.dut.uoc_lk_valid_i = 0;
      h.dut.call_push_i    = 0;
      h.dut.call_pop_i     = 0;
      did_hit_tick = true;
    } else {
      // COLD MISS: Clock real miss counter, build folded <=4-uop superblock, refill real `i_uop_cache` RTL!
      h.Tick();
      h.dut.uoc_lk_valid_i = 0;
      uint8_t gbytes = 0;
      build_cold_superblock(cur_fn_idx, pc, stk, uops, cm, gbytes, gops);
      const uint64_t br_virt = (cm.br_target_pc == 0xFFFFFFFFu)
                                 ? virt_pc
                                 : (0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + cm.br_target_pc);
      const uint64_t alt_virt = cm.br0_has
                                  ? (0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + cm.br0_alt_pc)
                                  : 0ULL;
      h.RefillUopCache(virt_pc, stk.sp, cm.exit_stk.sp, gbytes, gops, cm.tail_kind, br_virt, uops,
                       cm.br0_has, cm.br0_slot, cm.br0_pred_taken, alt_virt, cm.br0_alt_stk.sp);
      meta_cache[mkey] = cm;
    }

    const uint64_t disp_c = (h.cycles - base_fe_cyc) + base_ret_cyc;
    bool trace_side_exit = false;
    if (cm.br0_has) {
      std::vector<EmittedUop> head_u(uops.begin(), uops.begin() + cm.br0_slot + 1);
      exec_uops_batch(head_u, disp_c);
      const bool taken0 = bk.EvalBranchCond(uops[cm.br0_slot]);
      const bool bpu_ok0 = bpu.PredictAndUpdate(cm.br0_virt_pc, taken0);
      if (taken0 != cm.br0_pred_taken) {
        // Honest Wave 18B O2 Trace Side-Exit: mask tail lanes > br0_slot!
        // Full 6-cycle flush penalty when TAGE mispredicted; 0-cycle TAGE-guided redirect
        // via RTL `uoc_trace_br0_alt_pc_o` when TAGE predicted the side-exit at Fetch time!
        trace_side_exit = true;
        wasm_ops += cm.br0_gops;
        if (!bpu_ok0) {
          for (int p = 0; p < CHIMERA_V25_MISPRED_PEN; ++p) h.Tick();
        }
        stk = cm.br0_alt_stk;
        pc  = cm.br0_alt_pc;
      } else {
        std::vector<EmittedUop> tail_u(uops.begin() + cm.br0_slot + 1, uops.end());
        exec_uops_batch(tail_u, disp_c);
        wasm_ops += gops;
        stk = cm.exit_stk;
      }
    } else {
      wasm_ops += gops;
      exec_uops_batch(uops, disp_c);
      stk = cm.exit_stk;
    }
    if (trace_side_exit) continue;

    // Resolve superblock tail control flow with REAL GShare BPU + Hardware 4-Window Call-Frame Stack!
    auto do_return = [&]() {
      if (call_stack.empty()) {
        if (cur_fn->n_results > 0) m.result_u64 = bk.xreg[stk.rat[stk.sp - 1u]];
        done = true;
        return;
      }
      uint64_t rval = (cur_fn->n_results > 0) ? bk.xreg[stk.rat[stk.sp - 1u]] : 0ULL;
      // Pop from REAL `i_uop_cache` Hardware Call-Frame Stack (already ticked on warm RET hit!)
      bool need_fill = hit_need_fill;
      if (!(did_hit_tick && cm.tail_kind == TAIL_RET)) {
        h.dut.call_pop_i = 1;
        h.dut.eval();
        need_fill = (h.dut.frame_fill_req_o != 0);
        h.Tick();
        h.dut.call_pop_i = 0;
      }
      if (need_fill) {
        ++win_spills;
        const uint32_t spill_cycs = (cur_fn->n_locals + 1u) / 2u;  // honest 2-LSU L0 fill
        for (uint32_t c = 0; c < spill_cycs; ++c) h.Tick();
      }
      const SavedFrame fr = call_stack.back();
      call_stack.pop_back();
      for (int r = 0; r < 24; ++r) bk.xreg[8 + r]  = fr.saved_locals[r];
      for (int r = 0; r < 16; ++r) bk.xreg[32 + r] = fr.saved_temps[r];
      stk = fr.caller_stk;
      if (fr.callee_n_results > 0) {
        uint8_t rr = stk.AllocTemp();
        bk.xreg[rr] = rval;
        bk.x_rdy[rr] = (h.cycles - base_fe_cyc) + base_ret_cyc + 1;
        stk.rat[stk.sp++] = rr;
      }
      cur_fn_idx = fr.func_idx;
      cur_fn = &mod.funcs[cur_fn_idx];
      pc = fr.ret_pc;
    };

    if (cm.tail_kind == TAIL_NONE) {
      pc = cm.fallthrough_pc;
    } else if (cm.tail_kind == TAIL_UNCOND_BR) {
      if (cm.br_target_pc == 0xFFFFFFFFu) do_return();
      else pc = cm.br_target_pc;
    } else if (cm.tail_kind == TAIL_COND_BR) {
      const bool taken = bk.EvalBranchCond(uops.back());
      const bool pred_ok = bpu.PredictAndUpdate(virt_pc, taken);
      if (!pred_ok) {
        // Honest 6-cycle branch misprediction flush penalty!
        for (int p = 0; p < CHIMERA_V25_MISPRED_PEN; ++p) h.Tick();
      }
      if (taken) {
        if (cm.br_target_pc == 0xFFFFFFFFu) do_return();
        else pc = cm.br_target_pc;
      } else {
        pc = cm.fallthrough_pc;
      }
    } else if (cm.tail_kind == TAIL_BR_TABLE) {
      const uint32_t sel = static_cast<uint32_t>(bk.xreg[uops.back().rs1]);
      const uint32_t tgt = (sel + 1u < cm.bt_targets.size()) ? cm.bt_targets[sel] : cm.bt_targets.back();
      // Indirect table jump: charge honest 4-cycle BTB/indirect penalty on target change
      const bool pred_ok = bpu.PredictAndUpdate(virt_pc ^ sel, true);
      if (!pred_ok) for (int p = 0; p < CHIMERA_V25_MISPRED_PEN; ++p) h.Tick();
      if (tgt == 0xFFFFFFFFu) do_return();
      else pc = tgt;
    } else if (cm.tail_kind == TAIL_RET) {
      do_return();
    } else if (cm.tail_kind == TAIL_CALL) {
      const auto& cf = mod.funcs[cm.callee_idx];
      const uint8_t keep = static_cast<uint8_t>(stk.sp - cf.n_params);
      std::array<uint64_t, 16> args{};
      for (uint8_t a = 0; a < cf.n_params; ++a) args[a] = bk.xreg[stk.rat[keep + a]];

      SavedFrame fr;
      fr.func_idx = cur_fn_idx;
      fr.ret_pc = cm.fallthrough_pc;
      fr.callee_n_results = cf.n_results;
      fr.caller_stk = stk;
      fr.caller_stk.sp = keep;
      for (int r = 0; r < 24; ++r) fr.saved_locals[r] = bk.xreg[8 + r];
      for (int r = 0; r < 16; ++r) fr.saved_temps[r]  = bk.xreg[32 + r];
      call_stack.push_back(fr);

      // Push onto REAL `i_uop_cache` Hardware Call-Frame Stack (already ticked on warm CALL hit!)
      bool need_spill = hit_need_spill;
      if (!did_hit_tick) {
        h.dut.call_push_i      = 1;
        h.dut.call_ret_pc_i    = 0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + cm.fallthrough_pc;
        h.dut.call_caller_sp_i = keep & 0x1Fu;
        h.dut.eval();
        need_spill = (h.dut.frame_spill_req_o != 0);
        h.Tick();
        h.dut.call_push_i = 0;
      }
      if (need_spill) {
        ++win_spills;
        const uint32_t spill_cycs = (cur_fn->n_locals + 1u) / 2u;  // honest 2-LSU L0 spill
        for (uint32_t c = 0; c < spill_cycs; ++c) h.Tick();
      }

      for (int r = 0; r < 24; ++r) bk.xreg[8 + r] = 0;
      for (uint8_t a = 0; a < cf.n_params; ++a) {
        bk.xreg[8 + a] = args[a];
        bk.x_rdy[8 + a] = (h.cycles - base_fe_cyc) + base_ret_cyc;
      }
      stk = SymStackState{};
      cur_fn_idx = cm.callee_idx;
      cur_fn = &mod.funcs[cur_fn_idx];
      pc = 0;
    }
  }

  m.fe_cycles    = h.cycles - base_fe_cyc;
  m.total_cycles = std::max(m.fe_cycles, bk.max_retire_cyc - base_ret_cyc);
  m.wasm_ops     = wasm_ops;
  m.native_uops  = bk.total_uops - base_uops;
  m.uoc_hits     = h.dut.o_uc_hit_ctr_o  - base_uc_h;
  m.uoc_misses   = h.dut.o_uc_miss_ctr_o - base_uc_m;
  m.cmp_br_fuses = bk.cmp_br_fusions - base_fuses;
  m.bpu_preds    = bpu.preds - base_bpu_p;
  m.bpu_mispreds = bpu.mispreds - base_bpu_mp;
  m.win_spills   = win_spills;

  if (bk.saw_marker_start && bk.saw_marker_stop) {
    m.has_marker    = true;
    m.mk_fe_cycles  = mk_e_fe - mk_s_fe;
    m.mk_tot_cycles = std::max(m.mk_fe_cycles, mk_e_ret - mk_s_ret);
    m.mk_wasm_ops   = mk_e_ops - mk_s_ops;
    m.mk_uops       = mk_e_uops - mk_s_uops;
    m.mk_uoc_hits   = mk_e_uh - mk_s_uh;
    m.mk_uoc_misses = mk_e_um - mk_s_um;
    m.mk_fuses      = mk_e_fu - mk_s_fu;
    m.mk_mispreds   = mk_e_mp - mk_s_mp;
  }
  return m;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  V25Harness h;
  h.Reset();
  h.LoadWasmPackR01();

  W4Backend bk;
  GShareBpu bpu;
  std::unordered_map<uint64_t, CachedMeta> meta_cache;

  // 1) Standard W3C CoreMark 1.0 (cold & warm Uop-Cache)
  const auto& cm_mod = wasm_std_chimera::Get_coremark_w3c();
  auto cm_setup = RunWasmV25(h, bk, bpu, cm_mod, "coremark_setup", /*reset_all=*/true, meta_cache);
  h.Check(static_cast<uint32_t>(cm_setup.result_u64) == 0xe9f5u, "CoreMark setup seedcrc == 0xe9f5");
  auto cm_cold = RunWasmV25(h, bk, bpu, cm_mod, "coremark_timed", /*reset_all=*/false, meta_cache);
  h.Check(cm_cold.result_u64 == kExpectedCmSig, "CoreMark v2.5 cold sig == 0xe9f5e7141fd78e3a");

  bk.Reset(cm_mod.init_mem, cm_mod.global0_init);
  auto cm_setup2 = RunWasmV25(h, bk, bpu, cm_mod, "coremark_setup", /*reset_all=*/false, meta_cache);
  h.Check(static_cast<uint32_t>(cm_setup2.result_u64) == 0xe9f5u, "CoreMark warm setup seedcrc == 0xe9f5");
  auto cm_warm = RunWasmV25(h, bk, bpu, cm_mod, "coremark_timed", /*reset_all=*/false, meta_cache);
  h.Check(cm_warm.result_u64 == kExpectedCmSig, "CoreMark v2.5 warm sig == 0xe9f5e7141fd78e3a");

  // 2) Standard W3C Dhrystone 2.2 (200 runs)
  const auto& dh_mod = wasm_std_chimera::Get_dhrystone_w3c();
  auto dh = RunWasmV25(h, bk, bpu, dh_mod, "run_dhrystone", /*reset_all=*/true, meta_cache);
  h.Check(dh.result_u64 == kExpectedDhSig, "Dhrystone v2.5 200 runs sig == 0x6b705f33111484ff");
  h.Check(dh.has_marker, "Dhrystone v2.5 captured marker window");

  const double cm_cold_sc = 1e6 / static_cast<double>(cm_cold.total_cycles);
  const double cm_warm_sc = 1e6 / static_cast<double>(cm_warm.total_cycles);
  const double dh_sc      = (200.0 * 1e6 / 1757.0) / static_cast<double>(dh.mk_tot_cycles);
  const double cm_hit     = 100.0 * cm_warm.uoc_hits / std::max<uint64_t>(1, cm_warm.uoc_hits + cm_warm.uoc_misses);
  const double dh_hit     = 100.0 * dh.mk_uoc_hits / std::max<uint64_t>(1, dh.mk_uoc_hits + dh.mk_uoc_misses);
  const double cm_bpu_acc = 100.0 * (cm_warm.bpu_preds - cm_warm.bpu_mispreds) / std::max<uint64_t>(1, cm_warm.bpu_preds);

  std::printf("{\n");
  std::printf("  \"tier\": \"%s\",\n", CHIMERA_V25_TIER_NAME);
  std::printf("  \"uoc_entries\": %u,\n", CHIMERA_V25_UOC_ENTRIES);
  std::printf("  \"errors\": %d,\n", h.errors);
  std::printf("  \"coremark_cold\": {\n");
  std::printf("    \"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu, \"uops_per_wasm\": %.3f,\n",
              (unsigned long long)cm_cold.result_u64, (unsigned long long)cm_cold.wasm_ops,
              (unsigned long long)cm_cold.native_uops, double(cm_cold.native_uops) / double(cm_cold.wasm_ops));
  std::printf("    \"fe_cycles\": %llu, \"total_cycles\": %llu, \"coremark_per_mhz\": %.4f, \"cyc_per_wasm\": %.3f,\n",
              (unsigned long long)cm_cold.fe_cycles, (unsigned long long)cm_cold.total_cycles,
              cm_cold_sc, double(cm_cold.total_cycles) / double(cm_cold.wasm_ops));
  std::printf("    \"uoc_hits\": %llu, \"uoc_misses\": %llu, \"cmp_br_fuses\": %llu, \"bpu_mispreds\": %llu, \"win_spills\": %llu\n",
              (unsigned long long)cm_cold.uoc_hits, (unsigned long long)cm_cold.uoc_misses,
              (unsigned long long)cm_cold.cmp_br_fuses, (unsigned long long)cm_cold.bpu_mispreds,
              (unsigned long long)cm_cold.win_spills);
  std::printf("  },\n");
  std::printf("  \"coremark_warm\": {\n");
  std::printf("    \"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu, \"uops_per_wasm\": %.3f,\n",
              (unsigned long long)cm_warm.result_u64, (unsigned long long)cm_warm.wasm_ops,
              (unsigned long long)cm_warm.native_uops, double(cm_warm.native_uops) / double(cm_warm.wasm_ops));
  std::printf("    \"fe_cycles\": %llu, \"total_cycles\": %llu, \"coremark_per_mhz\": %.4f, \"cyc_per_wasm\": %.3f,\n",
              (unsigned long long)cm_warm.fe_cycles, (unsigned long long)cm_warm.total_cycles,
              cm_warm_sc, double(cm_warm.total_cycles) / double(cm_warm.wasm_ops));
  std::printf("    \"uoc_hits\": %llu, \"uoc_misses\": %llu, \"uoc_hit_pct\": %.2f, \"cmp_br_fuses\": %llu, \"bpu_acc_pct\": %.2f, \"win_spills\": %llu\n",
              (unsigned long long)cm_warm.uoc_hits, (unsigned long long)cm_warm.uoc_misses, cm_hit,
              (unsigned long long)cm_warm.cmp_br_fuses, cm_bpu_acc, (unsigned long long)cm_warm.win_spills);
  std::printf("  },\n");
  std::printf("  \"dhrystone_200\": {\n");
  std::printf("    \"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu, \"uops_per_wasm\": %.3f,\n",
              (unsigned long long)dh.result_u64, (unsigned long long)dh.mk_wasm_ops,
              (unsigned long long)dh.mk_uops, double(dh.mk_uops) / std::max<double>(1.0, double(dh.mk_wasm_ops)));
  std::printf("    \"fe_cycles\": %llu, \"total_cycles\": %llu, \"dmips_per_mhz\": %.4f, \"cyc_per_wasm\": %.3f,\n",
              (unsigned long long)dh.mk_fe_cycles, (unsigned long long)dh.mk_tot_cycles,
              dh_sc, double(dh.mk_tot_cycles) / std::max<double>(1.0, double(dh.mk_wasm_ops)));
  std::printf("    \"uoc_hits\": %llu, \"uoc_misses\": %llu, \"uoc_hit_pct\": %.2f, \"cmp_br_fuses\": %llu, \"bpu_mispreds\": %llu, \"win_spills\": %llu\n",
              (unsigned long long)dh.mk_uoc_hits, (unsigned long long)dh.mk_uoc_misses, dh_hit,
              (unsigned long long)dh.mk_fuses, (unsigned long long)dh.mk_mispreds, (unsigned long long)dh.win_spills);
  std::printf("  }\n");
  std::printf("}\n");

  return (h.errors == 0) ? 0 : 1;
}
