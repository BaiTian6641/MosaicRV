// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 17 — Chimera v2.5 5-Workload Multi-ISA Stress Testbench
// (`sim/tb/tb_chimera_v25_stress.cpp`)
// ============================================================================
// Drives LIVE Verilator `Vmosaic_chimera_v25_fe` RTL (`mosaic_chimera_v2_fe` +
// `mosaic_chimera_uop_cache` Peek-15->Emit-4 Post-Fold Native Superblock Cache +
// Hardware 8-Window Call-Frame Stack + Extended Imm-Fold + Hardware Compare+Branch
// Macro-Op Fusion + Live 66-bit Wrap-Safe Bounds Guard I08 & MSZ_32B) on all 5
// Wave 17 standard W3C `.wasm` stress workloads:
//   1. spec_like   (MCF-style graph walk + AST parser + hash/bsearch + int matmul)
//   2. tar_gz_xz   (POSIX ustar 512B + GZIP/DEFLATE LZ77 + XZ/LZMA2 + CRC32/CRC64)
//   3. lzma_7zip   (Adaptive 11-bit binary range coder + 4B hash-chain LZ77)
//   4. mem_corners (Unaligned crossers + STLF + 4KB/64KB aliasing + Tile-L0 + atomics)
//   5. net_switch  (L2/VLAN/IPv4/TCP-UDP + LPM Trie + XDP ACL VM + QoS WRR + CRC32)
//
// Plus dedicated LIVE RTL `I08` 66-bit bounds/wrap-around & `MSZ_32B` boundary
// verification directly on `Vmosaic_chimera_v25_fe`.
//
// Uses the EXACT calibrated W4-Chimera-MPU (`SKU=W4_STD`) OoO backend & 6x1024
// TAGE branch predictor from `sim/tb/tb_chimera_v25_std_benchmarks.cpp`.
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
#include "wasm_stress_data.h"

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

namespace {

constexpr uint32_t EMIT_W       = 4;
constexpr uint64_t kLinmemBase  = 0x80000000ULL;
constexpr uint64_t kLinmemLimit = wasm_stress_chimera::kLinmemLimit;
constexpr uint64_t kMarkerAddr  = kLinmemBase + 0x4000ULL;
constexpr uint32_t kMarkerStart = 0x54494D31u;
constexpr uint32_t kMarkerStop  = 0x54494D32u;
constexpr uint32_t kHwCapsFull  = 0x000FFF00u | 0xFFu;

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_VEC    = 7;

constexpr uint8_t MSZ_1B  = 0;
constexpr uint8_t MSZ_2B  = 1;
constexpr uint8_t MSZ_4B  = 2;
constexpr uint8_t MSZ_8B  = 3;
constexpr uint8_t MSZ_32B = 5;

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
constexpr uint8_t ALU_ROTL      = 32;
constexpr uint8_t ALU_ROTR      = 33;
constexpr uint8_t ALU_ROTLW     = 34;
constexpr uint8_t ALU_ROTRW     = 35;
constexpr uint8_t ALU_CLZ       = 36;
constexpr uint8_t ALU_CTZ       = 37;
constexpr uint8_t ALU_CPOP      = 38;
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

// Faithful 6x1024 TAGE Branch Predictor (matches shipping W4_STD `rtl/core/mosaic_predictor.sv`)
struct TageBpu {
  static constexpr int kNTables = 6;
  static constexpr int kSets = 1024;
  static constexpr int kHistLens[kNTables] = {4, 8, 16, 32, 64, 128};
  struct Entry { uint16_t tag = 0; int8_t ctr = 0; uint8_t u = 0; bool valid = false; };
  std::array<uint8_t, kSets> base{};
  std::array<std::array<Entry, kSets>, kNTables> tbl{};
  uint64_t ghr_lo = 0, ghr_hi = 0;
  uint64_t preds = 0, mispreds = 0;

  void Reset() {
    base.fill(2);
    for (auto& t : tbl) for (auto& e : t) e = Entry{};
    ghr_lo = ghr_hi = 0; preds = mispreds = 0;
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

// Calibrated W4-Chimera-MPU (`SKU=W4_STD`) OoO Backend:
// 4 ALU (1c), 2 MulDiv (3c mul / 12c div), Asymmetric 3 LSU (2 Load 2c + 1 Store 1c)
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
      case ALU_ROTL:      { uint32_t r = b & 63u; return r ? ((a << r) | (a >> (64u - r))) : a; }
      case ALU_ROTR:      { uint32_t r = b & 63u; return r ? ((a >> r) | (a << (64u - r))) : a; }
      case ALU_ROTLW:     { uint32_t r = b32 & 31u; uint32_t v = r ? ((a32 << r) | (a32 >> (32u - r))) : a32; return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v))); }
      case ALU_ROTRW:     { uint32_t r = b32 & 31u; uint32_t v = r ? ((a32 >> r) | (a32 << (32u - r))) : a32; return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v))); }
      case ALU_CLZ:       return f0 ? (a32 ? static_cast<uint64_t>(__builtin_clz(a32)) : 32ULL)
                                    : (a ? static_cast<uint64_t>(__builtin_clzll(a)) : 64ULL);
      case ALU_CTZ:       return f0 ? (a32 ? static_cast<uint64_t>(__builtin_ctz(a32)) : 32ULL)
                                    : (a ? static_cast<uint64_t>(__builtin_ctzll(a)) : 64ULL);
      case ALU_CPOP:      return f0 ? static_cast<uint64_t>(__builtin_popcount(a32))
                                    : static_cast<uint64_t>(__builtin_popcountll(a));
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
  int checks = 0;
  uint64_t cycles = 0;

  void Check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      std::fprintf(stderr, "[FAIL cyc=%llu] %s\n", (unsigned long long)cycles, msg.c_str());
      ++errors;
      if (errors >= 16) std::exit(1);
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
    dut.uoc_rf_uop_rd_i = 0; dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_rs3_i = 0;
    dut.uoc_rf_uop_op_i = 0; dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_amo_i = 0; dut.uoc_rf_uop_amo_aq_i = 0;
    dut.uoc_rf_uop_amo_rl_i = 0; dut.uoc_rf_uop_is_linmem_i = 0;
    dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0; dut.uoc_rf_uop_ztso_i = 0;
    dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0; dut.uoc_rf_uop_ext_alu_i = 0;
    dut.uoc_rf_uop_store_auth_i = 0; dut.uoc_rf_uop_macro_cont_prev_i = 0; dut.uoc_rf_uop_macro_cont_next_i = 0;
    for (int i = 0; i < 8; ++i) dut.uoc_rf_uop_imm_i[i] = 0;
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
    CfgWrite(CFG_MANIFEST, 0, 0, wasm_stress_chimera::kManifestSw0);
    CfgWrite(CFG_MANIFEST, 0, 1, wasm_stress_chimera::kManifestSw1);
    CfgWrite(CFG_MANIFEST, 0, 2, wasm_stress_chimera::kManifestSw2);
    CfgWrite(CFG_MANIFEST, 0, 3, wasm_stress_chimera::kManifestSw3);
    CfgWrite(CFG_LUT_CTRL, 0, 0, wasm_stress_chimera::kLutCtrlWord);
    for (const auto& e : wasm_stress_chimera::GetLutEntries()) {
      CfgWrite(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      CfgWrite(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      CfgWrite(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (const auto& c : wasm_stress_chimera::GetCamEntries()) {
      const uint16_t cam_idx = static_cast<uint16_t>(c.idx) << 5;
      CfgWrite(CFG_CAM, cam_idx, 0, c.mask);
      CfgWrite(CFG_CAM, cam_idx, 1, c.pat);
      CfgWrite(CFG_CAM, cam_idx, 2, c.ctrl);
      CfgWrite(CFG_CAM, cam_idx, 3, c.desc);
      CfgWrite(CFG_CAM, cam_idx, 4, c.imm);
    }
    const auto& prog = wasm_stress_chimera::GetParseVmProg();
    for (size_t i = 0; i < prog.size(); ++i) CfgWrite(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, prog[i]);
    for (const auto& t : wasm_stress_chimera::GetTplEntries()) CfgWrite(CFG_EMIT_TPL, t.idx, 0, t.word);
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
                      const std::vector<EmittedUop>& uops) {
    dut.uoc_rf_valid_i         = 1;
    dut.uoc_rf_pc_i            = start_pc;
    dut.uoc_rf_sp_entry_i      = sp_entry & 0x1Fu;
    dut.uoc_rf_sp_exit_i       = sp_exit & 0x1Fu;
    dut.uoc_rf_guest_bytes_i   = gbytes & 0x7Fu;
    dut.uoc_rf_guest_ops_i     = gops & 0xFu;
    dut.uoc_rf_tail_kind_i     = tail_kind & 0x7u;
    dut.uoc_rf_branch_tgt_pc_i = br_tgt;
    dut.uoc_rf_uop_valid_i     = 0;
    dut.uoc_rf_uop_cls_i = 0; dut.uoc_rf_uop_dom_i = 0;
    dut.uoc_rf_uop_rd_i = 0; dut.uoc_rf_uop_rs1_i = 0; dut.uoc_rf_uop_rs2_i = 0; dut.uoc_rf_uop_op_i = 0;
    dut.uoc_rf_uop_msz_i = 0; dut.uoc_rf_uop_aux_i = 0;
    dut.uoc_rf_uop_use_imm_i = 0; dut.uoc_rf_uop_is_linmem_i = 0;
    dut.uoc_rf_uop_flag0_i = 0; dut.uoc_rf_uop_flag1_i = 0; dut.uoc_rf_uop_ztso_i = 0;
    dut.uoc_rf_uop_wr_aux6_i = 0; dut.uoc_rf_uop_rd_aux6_i = 0; dut.uoc_rf_uop_ext_alu_i = 0;
    dut.uoc_rf_uop_store_auth_i = 0;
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
      if (u.cls == UOP_STORE) dut.uoc_rf_uop_store_auth_i |= (1u << k);
      SetField64(dut.uoc_rf_uop_imm_i, static_cast<uint32_t>(k * 64u), 64u, u.imm);
    }
    Tick();
    dut.uoc_rf_valid_i = 0;
  }
};

struct BlockEntry { uint8_t kind = 0; uint32_t cont_pc = 0; uint32_t end_pc = 0; };
struct ResolvedCfInfo {
  bool is_branch_like = false;
  uint8_t tail_kind = TAIL_NONE;
  uint32_t insn_bytes = 0, br_target_pc = 0, fallthrough_pc = 0, callee_idx = 0;
  std::vector<uint32_t> bt_targets;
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

std::unordered_map<uint32_t, ResolvedCfInfo> ResolveFunctionCf(const wasm_stress_chimera::WasmFunc& fn) {
  std::unordered_map<uint32_t, ResolvedCfInfo> out;
  std::vector<BlockEntry> stk;
  const auto& code = fn.code;
  uint32_t pc = 0;

  auto target_for_depth = [&](uint32_t depth) -> uint32_t {
    if (depth == stk.size()) return 0xFFFFFFFFu;
    const auto& be = stk[stk.size() - 1u - depth];
    return (be.kind == 2u) ? be.cont_pc : be.end_pc;
  };

  while (pc < code.size()) {
    const uint8_t op = code[pc];
    const uint32_t len = InsnLenAt(code, pc);
    auto cf_it = fn.cf.find(pc);
    if (op == 0x02 || op == 0x03 || op == 0x04) {
      const auto& n = cf_it->second;
      stk.push_back(BlockEntry{n.kind, n.cont_pc, static_cast<uint32_t>(n.end_pc)});
      if (op == 0x04) {
        ResolvedCfInfo ri;
        ri.is_branch_like = true;
        ri.tail_kind = TAIL_COND_BR;
        ri.insn_bytes = len;
        ri.fallthrough_pc = (n.else_pc >= 0) ? static_cast<uint32_t>(n.else_pc) : static_cast<uint32_t>(n.end_pc);
        ri.br_target_pc   = pc + len;
        out[pc] = ri;
      }
    } else if (op == 0x05) {
      ResolvedCfInfo ri;
      ri.is_branch_like = true; ri.tail_kind = TAIL_UNCOND_BR; ri.insn_bytes = len;
      ri.br_target_pc = stk.back().end_pc; ri.fallthrough_pc = stk.back().end_pc;
      out[pc] = ri;
    } else if (op == 0x0B) {
      if (stk.empty()) {
        ResolvedCfInfo ri;
        ri.is_branch_like = true; ri.tail_kind = TAIL_RET; ri.insn_bytes = len;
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
      const auto& bt = fn.br_tables.at(pc);
      ResolvedCfInfo ri;
      ri.is_branch_like = true; ri.tail_kind = TAIL_BR_TABLE; ri.insn_bytes = len;
      for (uint32_t d : bt.targets) ri.bt_targets.push_back(target_for_depth(d));
      out[pc] = ri;
    } else if (op == 0x0F) {
      ResolvedCfInfo ri;
      ri.is_branch_like = true; ri.tail_kind = TAIL_RET; ri.insn_bytes = len;
      out[pc] = ri;
    } else if (op == 0x10) {
      uint32_t p2 = pc + 1;
      uint32_t cidx = ReadUleb(code, p2);
      ResolvedCfInfo ri;
      ri.is_branch_like = true; ri.tail_kind = TAIL_CALL; ri.insn_bytes = len;
      ri.callee_idx = cidx; ri.fallthrough_pc = pc + len;
      out[pc] = ri;
    }
    pc += len;
  }
  return out;
}

struct SymStackState {
  std::array<uint8_t, 32> rat{};
  uint8_t sp = 0;
  uint8_t temp_ptr = 0;
  uint8_t AllocTemp(uint8_t e0 = 0, uint8_t e1 = 0, uint8_t e2 = 0) {
    for (uint8_t tries = 0; tries < 32u; ++tries) {
      uint8_t r = static_cast<uint8_t>(32u + ((temp_ptr + tries) & 31u));
      if (r == e0 || r == e1 || r == e2) continue;
      bool live = false;
      for (uint8_t k = 0; k < sp; ++k) {
        if (rat[k] == r) { live = true; break; }
      }
      if (!live) {
        temp_ptr = static_cast<uint8_t>((temp_ptr + tries + 1u) & 31u);
        return r;
      }
    }
    std::fprintf(stderr, "FATAL: Wasm operand stack depth > 31 (sp=%u)\n", unsigned(sp));
    std::exit(8);
  }
};

struct SavedFrame {
  uint32_t func_idx = 0;
  uint32_t ret_pc = 0;
  uint8_t  callee_n_results = 0;
  SymStackState caller_stk;
  std::array<uint64_t, 24> saved_locals{};
  std::array<uint64_t, 32> saved_temps{};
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
  uint64_t mk_preds      = 0;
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
};

V25Metrics RunWasmV25(V25Harness& h, W4Backend& bk, TageBpu& bpu,
                      const wasm_stress_chimera::StressWasmModule& mod,
                      const std::string& export_name, bool reset_cache,
                      std::unordered_map<uint64_t, CachedMeta>& meta_cache) {
  V25Metrics m;
  bk.Reset(mod.init_mem, mod.global0_init);
  if (reset_cache) {
    bpu.Reset();
    h.FenceI();
    meta_cache.clear();
  }

  std::vector<std::unordered_map<uint32_t, ResolvedCfInfo>> fn_cf(mod.funcs.size());
  for (size_t i = 0; i < mod.funcs.size(); ++i) {
    h.Check(mod.funcs[i].n_locals <= 24u, "Wasm function n_locals <= LOCAL_DEPTH(24)");
    fn_cf[i] = ResolveFunctionCf(mod.funcs[i]);
  }

  uint32_t cur_fn_idx = mod.exports.at(export_name);
  const auto* cur_fn = &mod.funcs[cur_fn_idx];
  uint32_t pc = 0;
  SymStackState stk;
  for (int r = 0; r < 24; ++r) bk.xreg[8 + r] = 0;
  for (int r = 0; r < 32; ++r) bk.xreg[32 + r] = 0;

  const uint64_t base_fe_cyc  = h.cycles;
  const uint64_t base_ret_cyc = bk.max_retire_cyc;
  const uint64_t base_uops    = bk.total_uops;
  const uint64_t base_fuses   = bk.cmp_br_fusions;
  const uint32_t base_uc_h    = h.dut.o_uc_hit_ctr_o;
  const uint32_t base_uc_m    = h.dut.o_uc_miss_ctr_o;
  const uint64_t base_bpu_p   = bpu.preds;
  const uint64_t base_bpu_mp  = bpu.mispreds;

  uint64_t wasm_ops = 0;
  uint64_t win_spills = 0;
  uint64_t mk_s_fe = 0, mk_s_ret = 0, mk_s_ops = 0, mk_s_uops = 0, mk_s_uh = 0, mk_s_um = 0, mk_s_fu = 0, mk_s_pr = 0, mk_s_mp = 0;
  uint64_t mk_e_fe = 0, mk_e_ret = 0, mk_e_ops = 0, mk_e_uops = 0, mk_e_uh = 0, mk_e_um = 0, mk_e_fu = 0, mk_e_pr = 0, mk_e_mp = 0;

  auto exec_uops_batch = [&](const std::vector<EmittedUop>& uops, uint64_t disp_c) {
    for (const auto& u : uops) {
      bool hs = false, he = false;
      bk.ExecUop(u, disp_c, hs, he);
      if (hs) {
        mk_s_fe = h.cycles; mk_s_ret = bk.max_retire_cyc; mk_s_ops = wasm_ops;
        mk_s_uops = bk.total_uops; mk_s_uh = h.dut.o_uc_hit_ctr_o;
        mk_s_um = h.dut.o_uc_miss_ctr_o; mk_s_fu = bk.cmp_br_fusions;
        mk_s_pr = bpu.preds; mk_s_mp = bpu.mispreds;
      }
      if (he) {
        mk_e_fe = h.cycles; mk_e_ret = bk.max_retire_cyc; mk_e_ops = wasm_ops;
        mk_e_uops = bk.total_uops; mk_e_uh = h.dut.o_uc_hit_ctr_o;
        mk_e_um = h.dut.o_uc_miss_ctr_o; mk_e_fu = bk.cmp_br_fusions;
        mk_e_pr = bpu.preds; mk_e_mp = bpu.mispreds;
      }
    }
  };

  auto build_cold_superblock = [&](uint32_t fidx, uint32_t start_pc, const SymStackState& in_stk,
                                   std::vector<EmittedUop>& out_uops, CachedMeta& out_meta,
                                   uint8_t& out_gbytes, uint8_t& out_gops) {
    const auto& fn = mod.funcs[fidx];
    const auto& code = fn.code;
    const auto& cfm = fn_cf[fidx];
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

    int last_imm_uop_idx = -1;
    int last_prod_uop_idx = -1;
    int last_cmp_uop_idx = -1;

    while (cur < code.size() && gops < 15u && gbytes < 112u) {
      const uint8_t op = code[cur];
      const uint32_t len = InsnLenAt(code, cur);
      if (gbytes + len > 120u && gops > 0) break;

      auto cf_it = cfm.find(cur);
      const bool is_cf_tail = (cf_it != cfm.end() && cf_it->second.is_branch_like);

      uint32_t need_uops = 1;
      if (op == 0x01 || op == 0x02 || op == 0x03 || (op == 0x0B && !is_cf_tail) || op == 0x20 || op == 0x1A) {
        need_uops = 0;
      } else if (op == 0x1B) {
        need_uops = 3;
      } else if (op == 0x42) {
        uint32_t pt = cur + 1;
        int64_t val = ReadSleb(code, pt);
        bool s32_ok = (val >= -2147483648LL && val <= 2147483647LL);
        if (!s32_ok) {
          uint32_t lo32 = static_cast<uint32_t>(val);
          need_uops = (lo32 == 0u) ? 2u : 3u;
        }
      } else if (op == 0x21 || op == 0x22) {
        need_uops = 2;
      } else if (op == 0x05 || op == 0x0C || op == 0x0F || (op == 0x0B && is_cf_tail) || op == 0x10) {
        need_uops = 0;
      } else if ((op == 0x04 || op == 0x0D) && last_cmp_uop_idx >= 0) {
        need_uops = 0;
      } else if (last_imm_uop_idx >= 0 &&
                 ((op >= 0x46 && op <= 0x4F) || (op >= 0x51 && op <= 0x5A) ||
                  op == 0x6A || op == 0x6B || (op >= 0x71 && op <= 0x78) ||
                  op == 0x7C || op == 0x7D || (op >= 0x83 && op <= 0x8A))) {
        need_uops = 0;
      }

      if (out_uops.size() + need_uops > EMIT_W && gops > 0) break;

      h.Tick();  // Honest cold ParseVM decode cycle!

      uint32_t p = cur + 1;
      bool stop_here = false;

      if (op == 0x01 || op == 0x02 || op == 0x03 || (op == 0x0B && !is_cf_tail)) {
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (is_cf_tail) {
        const auto& ri = cf_it->second;
        tail_kind = ri.tail_kind; ft_pc = ri.fallthrough_pc;
        br_tgt = ri.br_target_pc; callee = ri.callee_idx; bt_tgts = ri.bt_targets;
        if (op == 0x04 || op == 0x0D) {
          const uint8_t cond_r = s.rat[--s.sp];
          if (last_cmp_uop_idx >= 0 && static_cast<size_t>(last_cmp_uop_idx) + 1u == out_uops.size()) {
            auto& cu = out_uops[last_cmp_uop_idx];
            cu.cls = UOP_BRANCH; cu.rd = 0; cu.wr_aux6 = true; cu.rd_aux6 = true;
          } else {
            EmittedUop bu;
            bu.cls = UOP_BRANCH; bu.rs1 = cond_r; bu.op = ALU_SNE; bu.op_flag0 = true;
            bu.imm = br_tgt;
            out_uops.push_back(bu);
          }
        } else if (op == 0x0E) {
          const uint8_t sel_r = s.rat[--s.sp];
          EmittedUop bu;
          bu.cls = UOP_BRANCH; bu.rs1 = sel_r; bu.op = ALU_PASSB;
          out_uops.push_back(bu);
        }
        stop_here = true;
      } else if (op == 0x1A) {
        --s.sp;
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x20) {
        uint32_t lidx = ReadUleb(code, p);
        s.rat[s.sp++] = static_cast<uint8_t>(8u + lidx);
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x21 || op == 0x22) {
        uint32_t lidx = ReadUleb(code, p);
        uint8_t dst_loc = static_cast<uint8_t>(8u + lidx);
        uint8_t src_r = (op == 0x21) ? s.rat[--s.sp] : s.rat[s.sp - 1u];
        uint8_t check_n = (op == 0x21) ? s.sp : static_cast<uint8_t>(s.sp - 1u);
        bool alias = false;
        for (uint8_t k = 0; k < check_n; ++k) if (s.rat[k] == dst_loc) alias = true;
        if (alias) {
          uint8_t bak = s.AllocTemp();
          EmittedUop mv_bak;
          mv_bak.cls = UOP_ALU; mv_bak.op = ALU_ADD; mv_bak.rd = bak; mv_bak.rs1 = dst_loc; mv_bak.use_imm = true; mv_bak.imm = 0;
          out_uops.push_back(mv_bak);
          for (uint8_t k = 0; k < check_n; ++k) if (s.rat[k] == dst_loc) s.rat[k] = bak;
          EmittedUop mv_w;
          mv_w.cls = UOP_ALU; mv_w.op = ALU_ADD; mv_w.rd = dst_loc; mv_w.rs1 = src_r; mv_w.use_imm = true; mv_w.imm = 0;
          out_uops.push_back(mv_w);
        } else if (last_prod_uop_idx >= 0 && static_cast<size_t>(last_prod_uop_idx) + 1u == out_uops.size() &&
                   out_uops[last_prod_uop_idx].rd == src_r && src_r >= 32u) {
          out_uops[last_prod_uop_idx].rd = dst_loc;
        } else if (src_r != dst_loc) {
          EmittedUop mv_w;
          mv_w.cls = UOP_ALU; mv_w.op = ALU_ADD; mv_w.rd = dst_loc; mv_w.rs1 = src_r; mv_w.use_imm = true; mv_w.imm = 0;
          out_uops.push_back(mv_w);
        }
        if (op == 0x22) s.rat[s.sp - 1u] = dst_loc;
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x23) {
        (void)ReadUleb(code, p);
        uint8_t rd = s.AllocTemp();
        EmittedUop u;
        u.cls = UOP_LOAD; u.rd = rd; u.rs1 = 0; u.mem_size = MSZ_4B; u.use_imm = true;
        u.is_linmem = true; u.imm = kLinmemBase + 0x4020ULL;
        out_uops.push_back(u);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1; last_cmp_uop_idx = -1;
      } else if (op == 0x24) {
        (void)ReadUleb(code, p);
        uint8_t v_r = s.rat[--s.sp];
        EmittedUop u;
        u.cls = UOP_STORE; u.rs1 = v_r; u.mem_size = MSZ_4B; u.use_imm = true;
        u.is_linmem = true; u.op_flag0 = true; u.imm = kLinmemBase + 0x4020ULL;
        out_uops.push_back(u);
        last_imm_uop_idx = -1; last_prod_uop_idx = -1; last_cmp_uop_idx = -1;
      } else if (op == 0x41 || op == 0x42) {
        int64_t val = ReadSleb(code, p);
        if (op == 0x41) val = static_cast<int64_t>(static_cast<int32_t>(val));
        const bool s32_ok = (val >= -2147483648LL && val <= 2147483647LL);
        uint8_t rd = s.AllocTemp();
        if (s32_ok) {
          EmittedUop u;
          u.cls = UOP_ALU; u.op = ALU_PASSB; u.rd = rd; u.use_imm = true; u.imm = static_cast<uint64_t>(val);
          out_uops.push_back(u);
          s.rat[s.sp++] = rd;
          last_imm_uop_idx = static_cast<int>(out_uops.size()) - 1;
          last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
          last_cmp_uop_idx = -1;
        } else {
          // Honest 2- or 3-uop 64-bit constant materialization using compact signed 32-bit UOC immediates!
          const uint64_t uv = static_cast<uint64_t>(val);
          const uint32_t lo32 = static_cast<uint32_t>(uv);
          const uint32_t hi32 = static_cast<uint32_t>(uv >> 32);
          const uint32_t adj_hi = hi32 + ((lo32 >> 31) & 1u);
          const uint64_t s_hi = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(adj_hi)));
          const uint64_t s_lo = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(lo32)));
          EmittedUop u0;
          u0.cls = UOP_ALU; u0.op = ALU_PASSB; u0.rd = rd; u0.use_imm = true; u0.imm = s_hi;
          out_uops.push_back(u0);
          EmittedUop u1;
          u1.cls = UOP_ALU; u1.op = ALU_SLL; u1.rd = rd; u1.rs1 = rd; u1.use_imm = true; u1.imm = 32ULL;
          out_uops.push_back(u1);
          if (lo32 != 0u) {
            EmittedUop u2;
            u2.cls = UOP_ALU; u2.op = ALU_ADD; u2.rd = rd; u2.rs1 = rd; u2.use_imm = true; u2.imm = s_lo;
            out_uops.push_back(u2);
          }
          s.rat[s.sp++] = rd;
          last_imm_uop_idx = -1;
          last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
          last_cmp_uop_idx = -1;
        }
      } else if (op == 0x1B) {
        uint8_t c_r = s.rat[--s.sp], v2_r = s.rat[--s.sp], v1_r = s.rat[--s.sp];
        uint8_t tA = s.AllocTemp(c_r, v2_r, v1_r);
        uint8_t tB = s.AllocTemp(c_r, v2_r, tA);
        uint8_t rd = s.AllocTemp(tA, tB, 0);
        EmittedUop u0, u1, u2;
        u0.cls = UOP_ALU; u0.op = ALU_CZERO_EQZ; u0.rd = tA; u0.rs1 = v1_r; u0.rs2 = c_r;
        u1.cls = UOP_ALU; u1.op = ALU_CZERO_NEZ; u1.rd = tB; u1.rs1 = v2_r; u1.rs2 = c_r;
        u2.cls = UOP_ALU; u2.op = ALU_OR;        u2.rd = rd; u2.rs1 = tA;   u2.rs2 = tB;
        out_uops.push_back(u0); out_uops.push_back(u1); out_uops.push_back(u2);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1; last_cmp_uop_idx = -1;
      } else if (op >= 0x28 && op <= 0x35) {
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
      } else if (op >= 0x36 && op <= 0x3E) {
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
      } else if (op == 0x45 || op == 0x50 || op == 0xA7 || op == 0xAC || op == 0xAD ||
                 op == 0x67 || op == 0x68 || op == 0x69 || op == 0x79 || op == 0x7A || op == 0x7B) {
        uint8_t a_r = s.rat[--s.sp];
        uint8_t rd = s.AllocTemp();
        EmittedUop u;
        u.cls = UOP_ALU; u.rd = rd; u.rs1 = a_r;
        bool is_cmp = false;
        if      (op == 0x45) { u.op = ALU_SEQZ; u.op_flag0 = true;  is_cmp = true; }
        else if (op == 0x50) { u.op = ALU_SEQZ; u.op_flag0 = false; is_cmp = true; }
        else if (op == 0xA7 || op == 0xAC) { u.op = ALU_ADDW; u.use_imm = true; u.imm = 0; }
        else if (op == 0xAD) { u.op = ALU_ZEXT_W; }
        else if (op == 0x67) { u.op = ALU_CLZ;  u.op_flag0 = true; }
        else if (op == 0x68) { u.op = ALU_CTZ;  u.op_flag0 = true; }
        else if (op == 0x69) { u.op = ALU_CPOP; u.op_flag0 = true; }
        else if (op == 0x79) { u.op = ALU_CLZ;  u.op_flag0 = false; }
        else if (op == 0x7A) { u.op = ALU_CTZ;  u.op_flag0 = false; }
        else if (op == 0x7B) { u.op = ALU_CPOP; u.op_flag0 = false; }
        out_uops.push_back(u);
        s.rat[s.sp++] = rd;
        last_imm_uop_idx = -1; last_prod_uop_idx = static_cast<int>(out_uops.size()) - 1;
        last_cmp_uop_idx = is_cmp ? (static_cast<int>(out_uops.size()) - 1) : -1;
      } else {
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
            case 0x46: uop_op = ALU_SEQ;   f0 = true;  break; case 0x51: uop_op = ALU_SEQ;   break;
            case 0x47: uop_op = ALU_SNE;   f0 = true;  break; case 0x52: uop_op = ALU_SNE;   break;
            case 0x48: uop_op = ALU_SLT;   f0 = true;  break; case 0x53: uop_op = ALU_SLT;   break;
            case 0x49: uop_op = ALU_SLTU;  f0 = true;  break; case 0x54: uop_op = ALU_SLTU;  break;
            case 0x4A: uop_op = ALU_SGT;   f0 = true;  break; case 0x55: uop_op = ALU_SGT;   break;
            case 0x4B: uop_op = ALU_SGTU;  f0 = true;  break; case 0x56: uop_op = ALU_SGTU;  break;
            case 0x4C: uop_op = ALU_SLE;   f0 = true;  break; case 0x57: uop_op = ALU_SLE;   break;
            case 0x4D: uop_op = ALU_SLEU;  f0 = true;  break; case 0x58: uop_op = ALU_SLEU;  break;
            case 0x4E: uop_op = ALU_SGE;   f0 = true;  break; case 0x59: uop_op = ALU_SGE;   break;
            case 0x4F: uop_op = ALU_SGEU;  f0 = true;  break; case 0x5A: uop_op = ALU_SGEU;  break;
            case 0x6A: uop_op = ALU_ADDW;  break;             case 0x7C: uop_op = ALU_ADD;   break;
            case 0x6B: uop_op = ALU_SUBW;  break;             case 0x7D: uop_op = ALU_SUB;   break;
            case 0x71: uop_op = ALU_AND;   f0 = true;  break; case 0x83: uop_op = ALU_AND;   break;
            case 0x72: uop_op = ALU_OR;    f0 = true;  break; case 0x84: uop_op = ALU_OR;    break;
            case 0x73: uop_op = ALU_XOR;   f0 = true;  break; case 0x85: uop_op = ALU_XOR;   break;
            case 0x74: uop_op = ALU_SLLW;  break;             case 0x86: uop_op = ALU_SLL;   break;
            case 0x75: uop_op = ALU_SRAW;  break;             case 0x87: uop_op = ALU_SRA;   break;
            case 0x76: uop_op = ALU_SRLW;  break;             case 0x88: uop_op = ALU_SRL;   break;
            case 0x77: uop_op = ALU_ROTLW; break;             case 0x89: uop_op = ALU_ROTL;  break;
            case 0x78: uop_op = ALU_ROTRW; break;             case 0x8A: uop_op = ALU_ROTR;  break;
            default:
              std::fprintf(stderr, "FATAL: unhandled Wasm op 0x%02x at fn=%u pc=%u\n", op, fidx, cur);
              std::exit(4);
          }
          if (last_imm_uop_idx >= 0 && static_cast<size_t>(last_imm_uop_idx) + 1u == out_uops.size() &&
              out_uops[last_imm_uop_idx].rd == b_r) {
            auto& iu = out_uops[last_imm_uop_idx];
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
    out_gbytes = static_cast<uint8_t>(gbytes);
    out_gops   = static_cast<uint8_t>(gops);
  };

  std::vector<SavedFrame> call_stack;
  bool done = false;
  uint64_t guard = 0;

  while (!done && guard < 15000000ULL) {
    ++guard;
    if (pc >= cur_fn->code.size()) break;
    if (stk.sp == 0) stk.temp_ptr = 0;
    const uint64_t virt_pc = 0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + pc;
    const uint64_t mkey    = (virt_pc << 8) | (stk.sp & 0x1Fu);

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
      h.Check(h.dut.oob_trap_o == 0, "uop_cache live 66b bounds guard OK");
      uops = h.SampleEmitted();
      gops = h.dut.uoc_guest_ops_o;
      cm   = mit->second;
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
      h.Tick();
      h.dut.uoc_lk_valid_i = 0;
      h.dut.call_push_i    = 0;
      h.dut.call_pop_i     = 0;
      did_hit_tick = true;
    } else {
      h.Tick();
      h.dut.uoc_lk_valid_i = 0;
      uint8_t gbytes = 0;
      build_cold_superblock(cur_fn_idx, pc, stk, uops, cm, gbytes, gops);
      const uint64_t br_virt = (cm.br_target_pc == 0xFFFFFFFFu)
                                 ? virt_pc
                                 : (0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + cm.br_target_pc);
      h.RefillUopCache(virt_pc, stk.sp, cm.exit_stk.sp, gbytes, gops, cm.tail_kind, br_virt, uops);
      meta_cache[mkey] = cm;
    }

    wasm_ops += gops;
    const uint64_t disp_c = (h.cycles - base_fe_cyc) + base_ret_cyc;
    exec_uops_batch(uops, disp_c);
    stk = cm.exit_stk;

    auto do_return = [&]() {
      if (call_stack.empty()) {
        if (cur_fn->n_results > 0) m.result_u64 = bk.xreg[stk.rat[stk.sp - 1u]];
        done = true;
        return;
      }
      uint64_t rval = (cur_fn->n_results > 0) ? bk.xreg[stk.rat[stk.sp - 1u]] : 0ULL;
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
        const uint32_t spill_cycs = (cur_fn->n_locals + 1u) / 2u;
        for (uint32_t c = 0; c < spill_cycs; ++c) h.Tick();
      }
      const SavedFrame fr = call_stack.back();
      call_stack.pop_back();
      for (int r = 0; r < 24; ++r) bk.xreg[8 + r]  = fr.saved_locals[r];
      for (int r = 0; r < 32; ++r) bk.xreg[32 + r] = fr.saved_temps[r];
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
      const uint32_t tgt = (static_cast<size_t>(sel) + 1u < cm.bt_targets.size()) ? cm.bt_targets[sel] : cm.bt_targets.back();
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
      for (int r = 0; r < 32; ++r) fr.saved_temps[r]  = bk.xreg[32 + r];
      call_stack.push_back(fr);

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
        const uint32_t spill_cycs = (cur_fn->n_locals + 1u) / 2u;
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
    m.mk_preds      = mk_e_pr - mk_s_pr;
    m.mk_mispreds   = mk_e_mp - mk_s_mp;
  }
  return m;
}

// Live Hardware Chimera I08 66-bit Wrap-Safe Bounds & MSZ_32B Boundary Stress
int RunI08Msz32bCornerSuite(V25Harness& h) {
  const int c0 = h.checks;
  h.FenceI();
  h.SetLinmem(true, kLinmemBase, kLinmemLimit);

  // 1) MSZ_32B exact top boundary: offset = kLinmemLimit - 32 -> MUST PASS (bounds_ok=1, oob_trap=0)
  {
    EmittedUop u;
    u.cls = UOP_VEC; u.dom = 2; u.rd = 4; u.rs1 = 0; u.mem_size = MSZ_32B;
    u.use_imm = true; u.is_linmem = true; u.imm = kLinmemBase + (kLinmemLimit - 32ULL);
    h.RefillUopCache(0x000F0000ULL, 0, 0, 4, 1, TAIL_NONE, 0x000F0004ULL, {u});
    h.dut.uoc_lk_valid_i = 1; h.dut.uoc_lk_pc_i = 0x000F0000ULL; h.dut.uoc_lk_sp_i = 0;
    h.dut.eval();
    h.Check(h.dut.uoc_hit_o == 1 && h.dut.oob_trap_o == 0 && h.dut.emit_bounds_ok_o == 1,
            "I08/MSZ_32B exact top boundary (limit-32) PASSES live guard");
    h.dut.uoc_lk_valid_i = 0;
  }

  // 2) MSZ_32B 1-byte overflow: offset = kLinmemLimit - 31 -> MUST TRAP FAULT=24 & suppress emit!
  {
    EmittedUop u;
    u.cls = UOP_VEC; u.dom = 2; u.rd = 4; u.rs1 = 0; u.mem_size = MSZ_32B;
    u.use_imm = true; u.is_linmem = true; u.imm = kLinmemBase + (kLinmemLimit - 31ULL);
    h.RefillUopCache(0x000F0010ULL, 0, 0, 4, 1, TAIL_NONE, 0x000F0014ULL, {u});
    h.dut.uoc_lk_valid_i = 1; h.dut.uoc_lk_pc_i = 0x000F0010ULL; h.dut.uoc_lk_sp_i = 0;
    h.dut.eval();
    h.Check(h.dut.uoc_hit_o == 0 && h.dut.oob_trap_o == 1 && h.dut.trap_valid_o == 1 &&
            h.dut.trap_code_o == 24 && h.dut.emit_valid_o == 0,
            "I08/MSZ_32B 1-byte overflow (limit-31) TRAPS fault=24 & suppresses emit");
    h.dut.uoc_lk_valid_i = 0;
  }

  // 3) Dynamic sandbox shrink WITHOUT flushing UOC: cached limit-32 entry MUST immediately trap!
  h.SetLinmem(true, kLinmemBase, kLinmemLimit - 4096ULL);
  {
    h.dut.uoc_lk_valid_i = 1; h.dut.uoc_lk_pc_i = 0x000F0000ULL; h.dut.uoc_lk_sp_i = 0;
    h.dut.eval();
    h.Check(h.dut.uoc_hit_o == 0 && h.dut.oob_trap_o == 1 && h.dut.trap_code_o == 24 &&
            h.dut.emit_valid_o == 0,
            "I08 live shrink-without-flush immediately traps cached MSZ_32B entry");
    h.dut.uoc_lk_valid_i = 0;
  }

  // 4) 66-bit wrap-around attack: linmem_base near 2^64-16 + offset=32 -> 64b wraps, 66b catches!
  h.SetLinmem(true, 0xFFFFFFFFFFFFFFF0ULL, 0x10000ULL);
  {
    h.dut.uoc_lk_valid_i = 1; h.dut.uoc_lk_pc_i = 0x000F0000ULL; h.dut.uoc_lk_sp_i = 0;
    h.dut.eval();
    h.Check(h.dut.uoc_hit_o == 0 && h.dut.oob_trap_o == 1 && h.dut.trap_code_o == 24 &&
            h.dut.emit_valid_o == 0,
            "I08 66-bit wrap-around guard traps 64-bit address overflow fail-closed");
    h.dut.uoc_lk_valid_i = 0;
  }

  // Restore standard sandbox & flush
  h.SetLinmem(true, kLinmemBase, kLinmemLimit);
  h.FenceI();
  return h.checks - c0;
}

void PrintRunJson(const char* label, const V25Metrics& m, bool trailing_comma) {
  const uint64_t ops  = m.has_marker ? m.mk_wasm_ops   : m.wasm_ops;
  const uint64_t uops = m.has_marker ? m.mk_uops       : m.native_uops;
  const uint64_t fe   = m.has_marker ? m.mk_fe_cycles  : m.fe_cycles;
  const uint64_t cyc  = m.has_marker ? m.mk_tot_cycles : m.total_cycles;
  const uint64_t uh   = m.has_marker ? m.mk_uoc_hits   : m.uoc_hits;
  const uint64_t um   = m.has_marker ? m.mk_uoc_misses : m.uoc_misses;
  const uint64_t fu   = m.has_marker ? m.mk_fuses      : m.cmp_br_fuses;
  const uint64_t pr   = m.has_marker ? m.mk_preds      : m.bpu_preds;
  const uint64_t mp   = m.has_marker ? m.mk_mispreds   : m.bpu_mispreds;
  const double hit_pct = 100.0 * double(uh) / std::max<double>(1.0, double(uh + um));
  const double bpu_acc = 100.0 * double(pr - mp) / std::max<double>(1.0, double(pr));
  const double uop_ipc = double(uops) / std::max<double>(1.0, double(cyc));
  const double guest_ipc = double(ops) / std::max<double>(1.0, double(cyc));
  std::printf(
      "      \"%s\": {\"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu, "
      "\"uops_per_wasm\": %.3f, \"fe_cycles\": %llu, \"total_cycles\": %llu, "
      "\"uop_ipc\": %.3f, \"guest_ipc\": %.3f, \"uoc_hits\": %llu, \"uoc_misses\": %llu, "
      "\"uoc_hit_pct\": %.2f, \"cmp_br_fuses\": %llu, \"bpu_preds\": %llu, "
      "\"bpu_mispreds\": %llu, \"bpu_acc_pct\": %.2f, \"win_spills\": %llu}%s\n",
      label, (unsigned long long)m.result_u64, (unsigned long long)ops, (unsigned long long)uops,
      double(uops) / std::max<double>(1.0, double(ops)),
      (unsigned long long)fe, (unsigned long long)cyc, uop_ipc, guest_ipc,
      (unsigned long long)uh, (unsigned long long)um, hit_pct,
      (unsigned long long)fu, (unsigned long long)pr, (unsigned long long)mp, bpu_acc,
      (unsigned long long)m.win_spills, trailing_comma ? "," : "");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  V25Harness h;
  h.Reset();
  h.LoadWasmPackR01();

  // First verify live RTL I08 66-bit wrap-safe bounds & MSZ_32B boundary stress!
  const int i08_checks = RunI08Msz32bCornerSuite(h);

  W4Backend bk;
  TageBpu bpu;
  std::unordered_map<uint64_t, CachedMeta> meta_cache;

  const wasm_stress_chimera::StressWasmModule* mods[5] = {
      &wasm_stress_chimera::Get_spec_like(),
      &wasm_stress_chimera::Get_tar_gz_xz(),
      &wasm_stress_chimera::Get_lzma_7zip(),
      &wasm_stress_chimera::Get_mem_corners(),
      &wasm_stress_chimera::Get_net_switch(),
  };

  std::printf("{\n");
  std::printf("  \"tier\": \"%s\",\n", CHIMERA_V25_TIER_NAME);
  std::printf("  \"uoc_entries\": %u,\n", CHIMERA_V25_UOC_ENTRIES);
  std::printf("  \"i08_msz32b_checks\": %d,\n", i08_checks);
  std::printf("  \"workloads\": {\n");

  for (int i = 0; i < 5; ++i) {
    const auto& mod = *mods[i];
    auto cold = RunWasmV25(h, bk, bpu, mod, "run_workload", /*reset_cache=*/true, meta_cache);
    h.Check(cold.result_u64 == mod.expected_sig, mod.name + " cold sig matches Spike/V8 golden");
    h.Check(cold.has_marker, mod.name + " cold marker captured");

    auto warm = RunWasmV25(h, bk, bpu, mod, "run_workload", /*reset_cache=*/false, meta_cache);
    h.Check(warm.result_u64 == mod.expected_sig, mod.name + " warm sig matches Spike/V8 golden");
    h.Check(warm.has_marker, mod.name + " warm marker captured");

    std::printf("    \"%s\": {\n", mod.name.c_str());
    PrintRunJson("cold", cold, true);
    PrintRunJson("warm", warm, false);
    std::printf("    }%s\n", (i + 1 < 5) ? "," : "");
  }

  std::printf("  },\n");
  std::printf("  \"checks\": %d,\n", h.checks);
  std::printf("  \"errors\": %d\n", h.errors);
  std::printf("}\n");
  return (h.errors == 0) ? 0 : 1;
}
